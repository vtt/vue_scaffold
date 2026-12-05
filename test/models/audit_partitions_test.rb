require 'test_helper'

# The audit trail is partitioned by month on id (UUIDv7): ids are made in
# Ruby, the column default makes UUIDv7 for rows inserted without one, and
# partitions exist for this month and the months ahead.
class AuditPartitionsTest < ActiveSupport::TestCase
  Partitions = VueScaffold::AuditPartitions

  def partition_of(id) = VueScaffold::Audit.connection.select_value("SELECT tableoid::regclass::text FROM admin.audits WHERE id = #{VueScaffold::Audit.connection.quote(id)}")
  def this_month = "admin.audits_#{Date.current.strftime('%Y_%m')}"
  def version(uuid) = uuid[14]

  test 'the table is partitioned on id, with this month, the months ahead and a default' do
    assert_equal 'id', Partitions.key
    months = (0..Partitions::MONTHS_AHEAD).map { |n| "audits_#{(Date.current.beginning_of_month >> n).strftime('%Y_%m')}" }
    assert_empty months - Partitions.partitions
    assert_includes Partitions.partitions, 'audits_default'
    assert_empty Partitions.ensure!, 'nothing more to create'
  end

  test 'audits get UUIDv7 ids, and land in the partition of their month' do
    generated = VueScaffold::Audit.generate(event: 'updated', item_type: 'VueScaffold::User', item_id: SecureRandom.uuid)
    created = VueScaffold::Audit.create!(event: 'updated', item_type: 'VueScaffold::User', item_id: SecureRandom.uuid, data: {})
    raw = VueScaffold::Audit.connection.select_value("INSERT INTO admin.audits (event, data, created_at, updated_at) VALUES ('updated', '{}', now(), now()) RETURNING id")
    [ generated.id, created.id, raw ].each do |id|
      assert_equal '7', version(id), id
      assert_equal this_month, partition_of(id)
    end
    legacy = VueScaffold::Audit.create!(id: SecureRandom.uuid, event: 'updated', data: {}) # a UUIDv4 still has a home
    assert_equal 'admin.audits_default', partition_of(legacy.id)
  end

  test 'a month starts at the smallest UUIDv7 of its first millisecond' do
    ms = Time.utc(2026, 12, 1).to_i * 1000
    assert_equal "'#{format('%012x', ms).insert(8, '-')}-0000-0000-000000000000'", Partitions.bound('id', Date.new(2026, 12, 1), VueScaffold::Audit.connection)
    assert_raises(ArgumentError) { Partitions.bound('created_at', Date.new(2026, 12, 1), VueScaffold::Audit.connection) }
  end

  test 'partitions keep being created ahead as months go by' do
    travel 2.months do
      created = Partitions.ensure!
      assert_equal 2, created.size, created.inspect
      assert_includes Partitions.partitions, "audits_#{(Date.current.beginning_of_month >> Partitions::MONTHS_AHEAD).strftime('%Y_%m')}"
    end
  end

  test 'the deleted records of the recycle bin are found through the partitions' do
    deleted = VueScaffold::Audit.generate(event: 'deleted', item_type: 'Project', item_id: SecureRandom.uuid, object_data: { 'name' => 'gone' })
    child = VueScaffold::Audit.generate(event: 'deleted', item_type: 'Task', item_id: SecureRandom.uuid, parent_id: deleted.id)
    assert_equal deleted, VueScaffold::Audit.unscoped.where(item_type: 'Project', event: 'deleted', parent_id: nil).order(created_at: :desc).first
    assert_equal [ child.id ], VueScaffold::Audit.unscoped.where(parent_id: deleted.id).ids
    assert_equal deleted, VueScaffold::Audit.find(deleted.id)
  end

  test 'every table makes UUIDv7 ids' do
    defaults = VueScaffold::Audit.connection.select_rows(<<~SQL)
      SELECT c.table_schema || '.' || c.table_name, c.column_default FROM information_schema.columns c
      JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
      WHERE c.column_name = 'id' AND c.data_type = 'uuid' AND t.table_type = 'BASE TABLE' AND c.table_schema NOT IN ('pg_catalog', 'information_schema')
    SQL
    assert_operator defaults.size, :>, 10
    assert_equal [], defaults.reject { |_, default| [ 'uuidv7()', 'admin.vs_uuidv7()' ].include?(default) }
  end

  test 'the UUIDv7 SQL: built in on PostgreSQL 18+, the gem function before' do
    version = Struct.new(:database_version)
    assert_equal 'uuidv7()', Partitions.uuidv7_sql(version.new(180001))
    assert_equal 'admin.vs_uuidv7()', Partitions.uuidv7_sql(version.new(170005))
  end

  test 'before PostgreSQL 18, the gem makes UUIDv7 in SQL' do
    connection = VueScaffold::Audit.connection
    Partitions.create_uuidv7_function!(connection, force: true) # (created on its own before 18)
    now = connection.select_value('SELECT admin.vs_uuidv7()::text')
    at = connection.select_value("SELECT admin.vs_uuidv7('2026-12-01 00:00:00+00')::text")
    assert_equal [ '7', '7' ], [ version(now), version(at) ]
    assert_includes %w[8 9 a b], now[19]                                               # RFC 9562 variant
    assert_in_delta Time.now.to_f * 1000, now.delete('-')[0, 12].to_i(16), 5_000      # its time is now (ms)
    assert_equal Time.utc(2026, 12, 1).to_i * 1000, at.delete('-')[0, 12].to_i(16)
  ensure
    connection.execute('DROP FUNCTION IF EXISTS admin.vs_uuidv7(timestamptz)') if connection.database_version >= 180000 # before 18 the gem's tables use it
  end

  def retention(value) = VueScaffold::Configuration.unscoped.find_or_initialize_by(name: 'audits_retention_months').tap { |c| c.category = 'integer'; c.value = value.to_s }

  test "the retention setting: 0 = unlimited, otherwise never below the app's minimum" do
    assert_equal 6, VueScaffold.config.audits_minimum_retention_months
    assert retention(0).valid?
    assert retention(6).valid?
    assert retention(24).valid?
    [ 3, -1 ].each do |months|
      setting = retention(months)
      assert_not setting.valid?, months
      assert_match(/0 \(unlimited\) or at least 6 months/, setting.errors[:value].join)
    end
  end

  test 'months past the retention are removed whole; the rest, and the default partition, stay' do
    first = Date.current.beginning_of_month << 14
    Partitions.ensure!(from: first)
    old = (first >> 1)
    stamp = Time.utc(old.year, old.month, 15)
    gone = VueScaffold::Audit.generate(event: 'deleted', item_type: 'Project', item_id: SecureRandom.uuid, timestamp: stamp).tap { |a| a.update_columns(id: Random.uuid_v7.sub(/\A.{8}-.{4}/) { format('%012x', stamp.to_i * 1000).insert(8, '-') }) }
    assert_equal "admin.audits_#{old.strftime('%Y_%m')}", partition_of(gone.id)
    assert_empty Partitions.prune!                                                 # (0: unlimited)
    setting = retention(12).tap(&:save!)
    removed = VueScaffold::RequestContext.with_request_data(ip: '203.0.113.9', session: {}, user: VueScaffold::User.create!(login: 'keeper', name: 'Keeper', email: 'keeper@example.org', password: 'secret-pass-123', enabled: true, admin: true)) { Partitions.prune! } # (the daily check runs in someone's request)
    cutoff = Date.current << 12
    expected = (0..14).map { |n| first >> n }.select { |month| (month >> 1) <= cutoff }.map { |month| "audits_#{month.strftime('%Y_%m')}" }
    assert_equal expected.sort, removed.sort
    assert expected.any?
    assert_empty removed & Partitions.partitions
    assert_includes Partitions.partitions, "audits_#{Date.current.strftime('%Y_%m')}"
    assert_includes Partitions.partitions, 'audits_default'
    assert_not VueScaffold::Audit.unscoped.exists?(gone.id)
    entries = VueScaffold::Audit.unscoped.where(event: 'retention', item_type: 'VueScaffold::Configuration', item_id: setting.id)
    assert_equal removed.map { |name| name.delete_prefix('audits_').tr('_', '-') }.sort, entries.map { |e| e.meta['month'] }.sort # one per month, in the setting's history
    entries.each do |entry|
      assert_nil entry.operator                                                    # by the system, not the request's user
      assert_nil entry.ip_address
      assert_equal "admin.audits_#{Date.current.strftime('%Y_%m')}", partition_of(entry.id)
      assert_equal 12, entry.meta['months']
    end
    old_entry = entries.find { |e| e.meta['month'] == old.strftime('%Y-%m') }
    assert_equal 1, old_entry.meta['entries']
    assert_equal "Audit trail of #{old.strftime('%Y-%m')} removed (entries: 1; retention: 12 months)", VueScaffold::Audit.message_text(old_entry)
    assert_equal 'System', VueScaffold::Audit.operator_name(old_entry.operator, old_entry.ip_address)
    VueScaffold.config.audits_minimum_retention_months = 13                        # (a floor raised later: the setting reads as at least it)
    assert_equal 13, Partitions.retention_months
  ensure
    VueScaffold.config.audits_minimum_retention_months = 6
  end
end
