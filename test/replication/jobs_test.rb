require 'test_helper'

# Replicated jobs (§14), in the dummy app: this database a node of its own
# (so it alone is a majority), the app's backend the test adapter.
class ReplicationJobsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  R = VueScaffold::Replication
  Jobs = R::Jobs

  class AnyJob < ActiveJob::Base
    vs_replicated :any
    cattr_accessor :ran, default: []
    def perform(x) = (ran << x)
  end

  class ElsewhereJob < ActiveJob::Base
    vs_replicated owner: :away
    def perform = nil
  end

  class HereJob < ActiveJob::Base
    vs_replicated # the owner from replication.yml (jobs.owner: here)
    def perform = nil
  end

  class RetryingJob < ActiveJob::Base
    vs_replicated :any
    retry_on RuntimeError, wait: 0, attempts: 3
    def perform = raise('not yet')
  end

  class CronJob < ActiveJob::Base
    vs_cron '*/15 * * * *'
    def perform = nil
  end

  class OwnerCronJob < ActiveJob::Base
    vs_replicated # the owner from replication.yml (jobs.owner: here)
    vs_cron '0 0 1 1 *' # (yearly: never the slot of a test's own tick)
    def perform = nil
  end

  setup do
    # Ruby's clock off every cron slot of these tests (CronJob's */15): tick!
    # also starts a due slot, so a test running at :00, :15, :30 or :45 counted
    # CronJob's too (CI failed one matrix job in a few, at random). 7 minutes
    # past the quarter: within 8 of the real time (the database's own clock,
    # which the catch-up checks use, untouched); the cron tests give their slots
    now = Time.now.utc
    travel_to now.change(min: now.min - (now.min % 15) + 7)
    conn = ActiveRecord::Base.connection
    R.install!(conn)
    conn.execute(<<~SQL)
      INSERT INTO #{VueScaffold::SCHEMA}.vs_state (epoch, node, origin) VALUES (gen_random_uuid(), 'here', 1);
      INSERT INTO #{VueScaffold::SCHEMA}.vs_nodes (origin, node) VALUES (1, 'here');
    SQL
    R.instance_variable_set(:@settings, R::Settings.new('node' => 'here', 'address' => '127.0.0.1', 'password' => 'x', 'jobs' => { 'owner' => 'here' }))
    R::Claiming.reset!
    AnyJob.ran = []
  end

  teardown do
    travel_back
    R.remove_instance_variable(:@settings)
    R::Claiming.reset!
  end

  def row(id) = ActiveRecord::Base.connection.select_one("SELECT state, node, kind, owner FROM #{VueScaffold::SCHEMA}.vs_jobs WHERE id = '#{id}'")

  test 'an any-node job: queued in the replicated table, claimed, run through the app\'s backend once, done' do
    job = AnyJob.perform_later(7)
    assert_equal({ 'state' => 'pending', 'node' => nil, 'kind' => 'any', 'owner' => nil }, row(job.job_id))
    assert_enqueued_with(job: Jobs::RunJob, args: [ job.job_id ]) { assert_equal 1, Jobs.tick! }
    assert_equal 'running', row(job.job_id)['state']
    assert_equal 0, Jobs.tick!, 'not twice'
    perform_enqueued_jobs(only: Jobs::RunJob)
    assert_equal [ 7 ], AnyJob.ran
    assert_equal 'done', row(job.job_id)['state']
    assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_claims").to_i
  end

  test 'a job claimed, settled? asked: the app\'s connection left as Rails can reconnect it (found by the soak: raw_connection marked it dirty, and after a database restart every tick failed for good)' do
    conn = ActiveRecord::Base.connection
    conn.send(:with_raw_connection) { nil } # (materialized: the flag as it is now)
    conn.instance_variable_set(:@raw_connection_dirty, false)
    AnyJob.perform_later(1)
    assert_equal 1, Jobs.tick!, 'claimed (on this connection) and started'
    assert R.settled?
    assert_not conn.instance_variable_get(:@raw_connection_dirty), 'never marked dirty: Rails reconnects it'
    error = assert_raises(PG::UndefinedTable) { R::Sql.active_record(conn).select_value('SELECT 1 FROM no_such_table') }
    assert_match(/no_such_table/, error.message, 'the PG error, as on a connection of our own (callers rescue PG::Error)')
  end

  test 'an owner job runs on its owner only' do
    away = ElsewhereJob.perform_later
    here = HereJob.perform_later
    Jobs.tick!
    assert_equal 'pending', row(away.job_id)['state']
    assert_equal({ 'state' => 'running', 'node' => 'here', 'kind' => 'owner', 'owner' => 'here' }, row(here.job_id))
  end

  test 'an any-node job needs a majority: one node of two can\'t run it' do
    ActiveRecord::Base.connection.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (2, 'away', 'host=127.0.0.1 port=1 dbname=x')")
    job = AnyJob.perform_later(1)
    assert_equal 0, Jobs.tick!
    assert_equal 'pending', row(job.job_id)['state']
    assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_claims").to_i, 'its grant withdrawn'
  end

  test 'none dispatched while the node catches up; past CATCH_UP_MOST, as it serves again' do
    conn = ActiveRecord::Base.connection
    job = HereJob.perform_later
    conn.execute("UPDATE #{VueScaffold::SCHEMA}.vs_state SET catching_up_since = now(), behind = 5000, behind_at = now()")
    assert_equal 0, Jobs.tick!
    assert_equal 'pending', row(job.job_id)['state']
    conn.execute("UPDATE #{VueScaffold::SCHEMA}.vs_state SET catching_up_since = now() - interval '#{R::Node::CATCH_UP_MOST + 1} seconds'")
    assert_equal 1, Jobs.tick!
  end

  test 'a job\'s own retry queues it again for the cluster, any node may take it' do
    job = RetryingJob.perform_later
    Jobs.tick!
    perform_enqueued_jobs(only: Jobs::RunJob)
    assert_equal 'pending', row(job.job_id)['state']
  end

  test 'a cron slot is one job for the cluster: the same id and version on every node' do
    slot = Time.utc(2026, 12, 11, 10, 30)
    Jobs.cron!(ActiveRecord::Base.connection, slot + 10)
    Jobs.cron!(ActiveRecord::Base.connection, slot + 40)
    rows = ActiveRecord::Base.connection.select_rows("SELECT id, job_class FROM #{VueScaffold::SCHEMA}.vs_jobs")
    assert_equal [ [ Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_cron:#{CronJob.name}:#{slot.iso8601}"), CronJob.name ] ], rows
    Jobs.cron!(ActiveRecord::Base.connection, Time.utc(2026, 12, 11, 10, 31))
    assert_equal 1, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_jobs").to_i, '10:31 is no slot'
  end

  # Found in postgrid: each node wrote a slot's row with its own moment in
  # data's enqueued_at (ActiveJob's serialize); equal versions are never
  # told apart, so every slot differed on each node
  test 'a cron slot\'s data is the same whenever and wherever it is written: its enqueued_at the slot\'s' do
    slot = Time.utc(2026, 12, 11, 10, 30)
    id = Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_cron:#{CronJob.name}:#{slot.iso8601}")
    first = Jobs.cron_data(CronJob, id, slot)
    sleep 0.01
    assert_equal first, Jobs.cron_data(CronJob, id, slot) # (another node, a moment later)
    assert_equal '2026-12-11T10:30:00.000000000Z', first['enqueued_at']
    Jobs.cron!(ActiveRecord::Base.connection, slot + 10)
    assert_equal first, JSON.parse(ActiveRecord::Base.connection.select_value("SELECT data::text FROM #{VueScaffold::SCHEMA}.vs_jobs WHERE id = '#{id}'"))
  end

  # Found in postgrid: an owner cron job (vs_replicated, the owner from
  # replication.yml) had every slot's owner empty: none ever dispatched; then
  # its 568 waiting slots would all have run, one by one.
  test 'an owner cron job: its slots on jobs.owner; missed slots skipped, only the latest run' do
    R.instance_variable_set(:@settings, R::Settings.new('node' => 'here', 'address' => '127.0.0.1', 'password' => 'x', 'jobs' => { 'owner' => 'here' }, 'keep' => '1000d')) # (slots years old: within the keep)
    conn = ActiveRecord::Base.connection
    slots = [ Time.utc(2024, 1, 1), Time.utc(2025, 1, 1), Time.utc(2026, 1, 1) ]
    slots.each { |slot| Jobs.cron!(conn, slot) }
    rows = conn.select_rows("SELECT owner, kind FROM #{VueScaffold::SCHEMA}.vs_jobs WHERE job_class = '#{OwnerCronJob.name}'")
    assert_equal [ [ 'here', 'owner' ] ] * 3, rows
    other = OwnerCronJob.perform_later # (not a slot: queued by hand, never skipped)
    # its latest slot, the job queued by hand, and CronJob's latest (its */15 matches these slots too)
    assert_equal 3, Jobs.dispatch!(conn, R::Node.state(conn))
    states = conn.select_rows("SELECT created_at, state FROM #{VueScaffold::SCHEMA}.vs_jobs WHERE job_class = '#{OwnerCronJob.name}' AND id <> '#{other.job_id}' ORDER BY created_at")
    assert_equal %w[skipped skipped running], states.map(&:last)
    assert_equal 'running', row(other.job_id)['state']
  end

  # (found by the soak with a short keep: a node back from longer away ran a
  # slot the others had run and pruned; no voter's row refused its claim)
  test 'a cron slot older than the keep is skipped, the latest of its class too: its row may be pruned on every other node' do
    conn = ActiveRecord::Base.connection
    Jobs.cron!(conn, Time.utc(2026, 1, 1)) # (the default keep, 7 days: long past)
    Jobs.dispatch!(conn, R::Node.state(conn))
    assert_equal [ 'skipped' ], conn.select_values("SELECT state FROM #{VueScaffold::SCHEMA}.vs_jobs WHERE job_class = '#{OwnerCronJob.name}'")
  end

  test 'an owner cron job with no owner anywhere: not scheduled' do
    R.instance_variable_set(:@settings, R::Settings.new('node' => 'here', 'address' => '127.0.0.1', 'password' => 'x'))
    Jobs.cron!(ActiveRecord::Base.connection, Time.utc(2026, 1, 1))
    assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_jobs WHERE job_class = '#{OwnerCronJob.name}'").to_i
  end

  def running_on(node, conn = ActiveRecord::Base.connection)
    id = SecureRandom.uuid
    conn.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_jobs (id, job_class, data, kind, state, node, started_at) " \
                 "VALUES ('#{id}', '#{AnyJob.name}', '{}', 'any', 'running', #{node ? "'#{node}'" : 'NULL'}, now())")
    id
  end

  # A removed node's backend went with it: what it was running would stay
  # running for good (found in postgrid: a job left running on a node removed).
  test 'jobs running on a node removed for good are the cluster\'s again; a node not known yet is left alone' do
    conn = ActiveRecord::Base.connection
    conn.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_nodes (origin, node, state) VALUES (2, 'gone_one', 'gone'), (3, 'back', 'gone'), (4, 'back', 'active')")
    gone, back, unknown, here = running_on('gone_one'), running_on('back'), running_on('not_yet'), running_on('here')
    Jobs.release_gone!(conn)
    assert_equal({ 'state' => 'pending', 'node' => nil, 'kind' => 'any', 'owner' => nil }, row(gone))
    assert_equal 'running', row(back)['state'], 'its name is active again (rejoined): its own to release'
    assert_equal 'running', row(unknown)['state']
    assert_equal 'running', row(here)['state']
  end

  # A new node's database is a copy of another's, its backend's queue too.
  test 'a RunJob for a job running on another node does nothing' do
    id = running_on('elsewhere')
    ActiveRecord::Base.connection.execute("UPDATE #{VueScaffold::SCHEMA}.vs_jobs SET data = '#{JSON.generate(AnyJob.new(5).serialize)}' WHERE id = '#{id}'")
    Jobs::RunJob.perform_now(id)
    assert_equal [], AnyJob.ran
    assert_equal({ 'state' => 'running', 'node' => 'elsewhere', 'kind' => 'any', 'owner' => nil }, row(id))
  end

  test 'cron expressions' do
    every15 = Jobs::Cron.new('*/15 * * * *')
    assert every15.match?(Time.utc(2026, 1, 1, 3, 45))
    assert_not every15.match?(Time.utc(2026, 1, 1, 3, 44))
    weekdays = Jobs::Cron.new('0 9 * * 1-5')
    assert weekdays.match?(Time.utc(2026, 12, 11, 9, 0))   # a Friday
    assert_not weekdays.match?(Time.utc(2026, 12, 12, 9, 0)) # Saturday
    assert Jobs::Cron.new('0 0 1 * 0').match?(Time.utc(2026, 11, 1)) # the 1st or a Sunday
    assert_raises(ArgumentError) { Jobs::Cron.new('61 * * * *') }
  end

  # loaded as the class is: CRON for the backend (which reads it as it starts)
  def cluster_cron_job(name)
    Class.new(ActiveJob::Base) do
      define_singleton_method(:name) { name }
      vs_cluster_cron '0 0 31 2 *' # (February 31st: never a slot, its own tests' or the others')
      def perform = nil
    end
  end

  test 'vs_cluster_cron: with replication a cron slot for the cluster, no backend cron; without, the backend\'s cron and an ordinary job' do
    on = cluster_cron_job('ClusterOnJob')
    assert_not on.const_defined?(:CRON, false), 'with replication: not the backend\'s cron too (every node would run it)'
    assert_equal Jobs::Cron, on.vs_cron_schedule.class
    assert_equal [ :any, nil ], on.vs_replicated_as
    R.instance_variable_set(:@settings, nil)
    off = cluster_cron_job('ClusterOffJob')
    assert_equal '0 0 31 2 *', off::CRON
    assert_nil off.vs_cron_schedule
    assert_enqueued_jobs(1) { off.perform_later } # (the test adapter, not admin.vs_jobs)
  end

  test 'replication off: an ordinary job' do
    R.instance_variable_set(:@settings, nil)
    assert_enqueued_with(job: AnyJob) { AnyJob.perform_later(1) }
  end
end
