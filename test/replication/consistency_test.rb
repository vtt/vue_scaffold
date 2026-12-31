require 'test_helper'
require_relative 'harness'

# The consistency check (§15) on the harness's nodes.
class ReplicationConsistencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication

  setup do
    @a, @b, @c = @nodes = H.build(3)
    @p1 = @a.value("INSERT INTO app.parents (name, n, tags, prefs, starts_on, ends_on) VALUES ('one', 1, '[1,2]', '{\"x\": 1}', 1, 2) RETURNING id")
    @p2 = @b.value("INSERT INTO app.parents (name, body, updated_at) VALUES ('two', repeat('long ', 1000), now()) RETURNING id")
    @c1 = @a.value("INSERT INTO app.children (parent_id, name) VALUES ('#{@p1}', 'kid') RETURNING id")
    account = SecureRandom.uuid # (a unique value: claimed from the other nodes first, §10)
    conns = [ @b, @c ].map { |n| [ n.origin, R::Sql.connect(n.conninfo) ] }
    assert R::Claims.new(@a.sql, conns).claim('app.accounts', account, { 'id' => account, 'login' => 'ann', 'email' => 'ann@example.org' }).ok?
    conns.each { |_, conn| conn.close }
    @a.exec("INSERT INTO app.accounts (id, login, email) VALUES ('#{account}', 'ann', 'ann@example.org')")
    200.times { |i| @c.exec("INSERT INTO app.parents (name, n) VALUES ('bulk #{i}', #{i})") }
    H.sync(@nodes)
  end

  teardown { H.teardown(@nodes) }

  def check(from, to, settle: -> { true }, **options)
    id = R::Consistency.check!(from.sql, peers: [ [ to.origin, to.name, to.conninfo ] ], connect: ->(info) { R::Sql.connect(info) }, settle: settle, **options).first
    row = from.sql.select_rows("SELECT state, tables, rows, mismatches, busy, detail, error FROM admin.vs_checks WHERE id = '#{id}'").first
    { state: row[0], tables: row[1].to_i, rows: row[2].to_i, mismatches: row[3].to_i, busy: row[4].to_i, detail: JSON.parse(row[5]), error: row[6] }
  end

  # a write that bypasses replication (capture off): how a bug, or a manual fix, makes nodes differ
  def silently(node, sql)
    node.exec("BEGIN; ALTER TABLE app.parents DISABLE TRIGGER USER; ALTER TABLE app.children DISABLE TRIGGER USER; ALTER TABLE app.accounts DISABLE TRIGGER USER; #{sql}; " \
              'ALTER TABLE app.parents ENABLE TRIGGER USER; ALTER TABLE app.children ENABLE TRIGGER USER; ALTER TABLE app.accounts ENABLE TRIGGER USER; COMMIT')
  end

  test 'nodes that converged: ok, every row compared' do
    result = check(@a, @b)
    assert_equal 'ok', result[:state], result[:error]
    assert_equal 5, result[:tables] # app's 3, and the gem's own replicated vs_nodes, vs_jobs
    assert_equal 202 + 1 + 1 + 3, result[:rows] # (the 3 nodes' membership rows)
    assert_equal 'ok', check(@b, @c)[:state]
  end

  test 'a value changed, a row missing, a row extra: each reported, with the columns' do
    silently(@b, "UPDATE app.parents SET name = 'changed', n = 9 WHERE id = '#{@p1}'")
    silently(@b, "DELETE FROM app.children WHERE id = '#{@c1}'")
    ghost = nil
    silently(@b, "INSERT INTO app.accounts (id, login) VALUES ('#{ghost = SecureRandom.uuid}', 'ghost')")
    result = check(@a, @b)
    assert_equal 'mismatch', result[:state]
    assert_equal 3, result[:mismatches]
    found = result[:detail].to_h { |m| [ m['id'], [ m['table'], m['kind'], m['columns'] ] ] }
    assert_equal [ 'app.parents', 'differs', %w[n name] ], found[@p1]
    assert_equal [ 'app.children', 'missing_there', [] ], found[@c1]
    assert_equal [ 'app.accounts', 'missing_here', [] ], found[ghost]
    assert_equal 'ok', check(@a, @c)[:state], 'c was not touched'
  end

  test 'versions that differ with the same values: a mismatch in __vs_sync__' do
    silently(@b, "UPDATE app.parents SET __vs_sync__ = __vs_sync__ || '{\"name\": 1}' WHERE id = '#{@p2}'")
    result = check(@a, @b)
    assert_equal [ [ @p2, %w[__vs_sync__] ] ], result[:detail].map { |m| [ m['id'], m['columns'] ] }
  end

  test 'a replicated table dropped (its vs_tables row kept): not compared, on every node or one only' do
    @nodes.each { |node| node.exec('DROP TABLE app.accounts') }
    result = check(@a, @b)
    assert_equal 'ok', result[:state], result[:error]
    assert_equal 4, result[:tables]
    assert_equal 1, @a.value("SELECT count(*) FROM admin.vs_tables WHERE name = 'app.accounts'").to_i, 'its row stays (its number is in the log)'

    @c.exec('DROP TABLE app.children') # (dropped on one node only: a deploy under way)
    assert_equal [ 'ok', 3 ], check(@c, @a).values_at(:state, :tables)
    assert_equal 'ok', check(@a, @c)[:state] # (there only: skipped as not replicated there yet)
  end

  test "a dropped table's vs_tables row on one node only (pruned there, or a copy joined since): no settings difference" do
    @nodes.each { |node| node.exec('DROP TABLE app.accounts') }
    @b.exec("DELETE FROM admin.vs_tables WHERE name = 'app.accounts'")
    assert_equal 'ok', check(@a, @b)[:state]
    assert_equal '[]', @a.value("SELECT settings::text FROM admin.vs_checks WHERE peer = 'b'")
    assert_nil R::Alerts.current(@a.sql)['settings:b']
  end

  test 'local columns are not compared' do
    silently(@b, "UPDATE app.parents SET child_count = 99 WHERE id = '#{@p1}'")
    assert_equal 'ok', check(@a, @b)[:state]
  end

  test 'changes on their way are not mismatches: compared again once delivered' do
    @a.exec("UPDATE app.parents SET name = 'renamed' WHERE id = '#{@p2}'")
    @a.exec("INSERT INTO app.parents (name) VALUES ('new')")
    @b.exec("DELETE FROM app.children WHERE id = '#{@c1}'")
    result = check(@a, @b, settle: -> { H.sync(@nodes); true })
    assert_equal 'ok', result[:state]
    assert_equal 0, result[:mismatches]
  end

  test 'replication behind: what still differs is unsettled, not a mismatch' do
    @a.exec("UPDATE app.parents SET name = 'not delivered' WHERE id = '#{@p2}'")
    result = check(@a, @b, settle: -> { false })
    assert_equal 'unsettled', result[:state]
  end

  test 'the default wait: positions (each node where either was after the scan)' do
    @a.exec("UPDATE app.parents SET name = 'on its way' WHERE id = '#{@p2}'")
    delivered = Thread.new { sleep 1; H.deliver(@a, @b) }
    id = R::Consistency.check!(@a.sql, peers: [ [ @b.origin, 'b', @b.conninfo ] ], connect: ->(info) { R::Sql.connect(info) }).first
    delivered.join
    assert_equal 'ok', @a.value("SELECT state FROM admin.vs_checks WHERE id = '#{id}'")
  end

  # Found in production, twice (admin.vs_jobs: rows made and done within
  # minutes): a row committed on the peer while the check scanned, read there
  # but not yet delivered here, then compared again at once (the wait only
  # covered where the nodes were when the check began): a mismatch for a
  # row on its way. The wait covers where they were after the scan.
  test 'a row committed while the check scans, on its way: waited for, not a mismatch' do
    original = R::Consistency.method(:buckets)
    delivery = nil
    R::Consistency.define_singleton_method(:buckets) do |conn, epoch, table, cols, width|
      if table == 'app.parents' && delivery.nil? && conn.select_value('SELECT current_database()') == ReplicationConsistencyTest.peer_db
        conn.execute("INSERT INTO app.parents (name) VALUES ('made during the scan')") # (committed just before its table is read there)
        delivery = Thread.new { sleep 1; H.deliver(ReplicationConsistencyTest.peer, ReplicationConsistencyTest.here) }
      end
      original.call(conn, epoch, table, cols, width)
    end
    ReplicationConsistencyTest.peer, ReplicationConsistencyTest.here = @b, @a
    ReplicationConsistencyTest.peer_db = @b.value('SELECT current_database()')
    id = R::Consistency.check!(@a.sql, peers: [ [ @b.origin, 'b', @b.conninfo ] ], connect: ->(info) { R::Sql.connect(info) }).first
    delivery&.join
    assert delivery, 'the write was made during the scan'
    assert_equal [ 'ok', '0' ], @a.sql.select_rows("SELECT state, mismatches::text FROM admin.vs_checks WHERE id = '#{id}'").first
  ensure
    R::Consistency.define_singleton_method(:buckets, original) if original
  end

  class << self
    attr_accessor :peer, :here, :peer_db
  end

  test 'a peer down: unreachable, no alert of its own (its "not answering" alert says so)' do
    id = R::Consistency.check!(@a.sql, peers: [ [ @c.origin, 'c', 'host=127.0.0.1 port=1 dbname=x' ] ], connect: ->(info) { R::Sql.connect(info) }).first
    assert_equal 'unreachable', @a.value("SELECT state FROM admin.vs_checks WHERE id = '#{id}'")
    assert_nil R::Alerts.current(@a.sql).keys.find { |k| k.start_with?('check_failed') }
  end

  test 'a mismatch, or a failed check, raises an alert' do
    silently(@b, "UPDATE app.parents SET name = 'changed' WHERE id = '#{@p1}'")
    check(@a, @b)
    assert_match(/1 row\(s\) differ between this node and b/, R::Alerts.current(@a.sql)['inconsistent:b'])
    failed = check(@a, @c, tables: %w[app.nothing])
    assert_equal 'failed', failed[:state]
    assert_match(/The consistency check with c failed: .*not a replicated table/, R::Alerts.current(@a.sql)['check_failed:c'])
  end

  test "settings that differ from the peer's: kept with the check, an alert naming each; the same: none" do
    @b.exec("UPDATE admin.vs_tables SET unique_opt_out = ARRAY['app.accounts_email'] WHERE name = 'app.accounts'")
    @b.exec("UPDATE admin.vs_tables SET local_columns = '{}' WHERE name = 'app.parents'")
    assert_equal 'ok', check(@a, @b)[:state], 'the rows still agree'
    differences = JSON.parse(@a.value('SELECT settings FROM admin.vs_checks ORDER BY started_at DESC LIMIT 1'))
    assert_equal [ { 'table' => 'app.accounts', 'setting' => 'vs_unique_after_the_fact', 'here' => [], 'there' => [ 'app.accounts_email' ] },
                   { 'table' => 'app.parents', 'setting' => 'vs_local_columns', 'here' => [ 'child_count' ], 'there' => [] } ], differences
    alert = R::Alerts.current(@a.sql)['settings:b']
    assert_match(/differ from b's .*app.accounts vs_unique_after_the_fact: here none; there app.accounts_email; app.parents vs_local_columns: here child_count; there none/, alert)
    check(@a, @c)
    assert_equal '[]', @a.value("SELECT settings::text FROM admin.vs_checks WHERE peer = 'c'")
    assert_nil R::Alerts.current(@a.sql)['settings:c']
    @b.exec('DROP FUNCTION admin.vs_table_settings()') # (a peer of an older version, mid-deploy: not compared)
    check(@a, @b)
    assert_nil R::Alerts.current(@a.sql)['settings:b']
  end

  # (vs_peer is the server's role, shared with every database there: its
  # password is never touched here; a superuser connection takes the role)
  test 'as vs_peer: the check functions are granted, the tables not' do
    @b.exec("DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'vs_peer') THEN CREATE ROLE vs_peer; END IF; END $$")
    @b.exec(R::Schema.privileges_sql)
    as_peer = ->(info) { R::Sql.connect(info).tap { |conn| conn.execute('SET ROLE vs_peer') } }
    id = R::Consistency.check!(@a.sql, peers: [ [ @b.origin, 'b', @b.conninfo ] ], connect: as_peer, settle: -> { true }).first
    assert_equal 'ok', @a.value("SELECT state FROM admin.vs_checks WHERE id = '#{id}'"), @a.value("SELECT error FROM admin.vs_checks WHERE id = '#{id}'")
    peer = as_peer.call(@b.conninfo)
    assert_raises(PG::InsufficientPrivilege) { peer.select_value('SELECT count(*) FROM app.parents') }
    assert_operator peer.select_rows('SELECT * FROM admin.vs_table_settings()').size, :>, 0, 'its settings too'
  ensure
    peer&.close
  end
end
