require 'test_helper'
require_relative 'harness'

# Dropping tombstones (§9.4): only once every node has the delete, this node
# has everything each node wrote before it had it, and it's older than the
# log's keep. Kept for ever, they grew about 3.3 million a day in the 5-day
# soak (the item it pointed to).
class ReplicationTombstonesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  KEEP = 3600

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) }

  def tomb(node, id)
    row = node.rows("SELECT seq_origin, seq, acked_at IS NOT NULL, fence::text FROM admin.vs_tombstones WHERE id = '#{id}'").first
    row && { origin: row[0]&.to_i, seq: row[1]&.to_i, acked: row[2] == 't', fence: row[3] && JSON.parse(row[3]) }
  end

  def prune(node) = R::Node.prune_tombstones!(node.sql, keep_seconds: KEEP)

  def age(node, id) = node.exec("UPDATE admin.vs_tombstones SET at = now() - interval '2 hours' WHERE id = '#{id}'")

  def head(node) = node.value("SELECT max(seq) FROM admin.vs_transactions WHERE origin = #{node.origin}").to_i

  # a parent made on a, everywhere, then deleted on a
  def deleted
    id = @a.value("INSERT INTO app.parents (name) VALUES ('gone') RETURNING id")
    H.sync(@nodes)
    @a.exec("DELETE FROM app.parents WHERE id = '#{id}'")
    id
  end

  test 'a tombstone learns the transaction it was written in: this node\'s at commit, a peer\'s from the batch' do
    id = deleted
    assert_equal({ origin: @a.origin, seq: head(@a), acked: false, fence: nil }, tomb(@a, id))
    H.deliver(@a, @b)
    assert_equal [ @a.origin, head(@a) ], tomb(@b, id).values_at(:origin, :seq)
  end

  test 'kept until every node has the delete; fenced by heads recorded after; dropped once this node has everything up to them and it\'s older than the keep' do
    id = deleted
    H.deliver(@a, @b)
    H.deliver(@a, @c) # (c too: its record taken back below)
    @a.exec("UPDATE admin.vs_peer_positions SET seq = 0 WHERE peer = #{@c.origin} AND origin = #{@a.origin}") # (as if c lacked it)
    prune(@a)
    assert_not tomb(@a, id)[:acked], 'c lacks it'
    H.sync(@nodes)
    prune(@a)
    assert tomb(@a, id)[:acked]
    assert_nil tomb(@a, id)[:fence], 'the heads known were recorded before'
    H.sync(@nodes) # (hellos: the heads again)
    prune(@a)
    assert_equal({ @b.origin.to_s => head(@b), @c.origin.to_s => head(@c) }, tomb(@a, id)[:fence])
    assert_equal 0, prune(@a), 'younger than the keep'
    age(@a, id)
    assert_equal 1, prune(@a)
    assert_nil tomb(@a, id)
  end

  test 'a node\'s write from before it had the delete, not here yet: kept until it arrives' do
    id = deleted
    other = @c.value("INSERT INTO app.parents (name) VALUES ('c wrote this') RETURNING id") # (c's, not sent to a)
    [ [ @a, @b ], [ @a, @c ], [ @b, @a ], [ @b, @c ], [ @c, @b ] ].each { |from, to| H.deliver(from, to) }
    prune(@a)
    assert tomb(@a, id)[:acked]
    [ [ @a, @b ], [ @a, @c ] ].each { |from, to| H.deliver(from, to) } # (heads again, after the acknowledgement)
    prune(@a)
    fence = tomb(@a, id)[:fence]
    assert_equal head(@c), fence[@c.origin.to_s]
    age(@a, id)
    assert_equal 0, prune(@a), "c's write isn't here yet"
    H.deliver(@c, @a)
    assert @a.value("SELECT count(*) FROM app.parents WHERE id = '#{other}'").to_i.positive?
    assert_equal 1, prune(@a)
  end

  test 'tombstones from before this: their transaction found in the log, or acknowledged when the log was pruned past it' do
    id = deleted
    @a.exec("UPDATE admin.vs_tombstones SET xid = NULL, seq = NULL, seq_origin = NULL, at = NULL WHERE id = '#{id}'")
    old = SecureRandom.uuid
    num = @a.value("SELECT num FROM admin.vs_tables WHERE name = 'app.parents'")
    @a.exec("INSERT INTO admin.vs_tombstones (tbl, id, life, v) VALUES (#{num}, '#{old}', 1, 1)")
    @a.exec("UPDATE admin.vs_tombstones SET xid = NULL, seq = NULL, seq_origin = NULL, at = NULL WHERE id = '#{old}'") # (its delete pruned from the log)
    prune(@a)
    assert_equal [ @a.origin, head(@a) ], tomb(@a, id).values_at(:origin, :seq)
    assert tomb(@a, old)[:acked]
  end

  test 'membership changed after a fence: fenced again' do
    id = deleted
    H.sync(@nodes)
    prune(@a)
    H.sync(@nodes) # (heads again)
    prune(@a)
    assert tomb(@a, id)[:fence]
    R::Node.add_peer!(@a.sql, origin: 99, node: 'z', conninfo: 'host=nowhere')
    prune(@a)
    assert_equal [ false, nil ], tomb(@a, id).values_at(:acked, :fence), 'z holds nothing yet'
  end

  test 'a delete renewed (a later life\'s) starts over' do
    id = deleted
    H.sync(@nodes)
    H.sync(@nodes)
    prune(@a)
    assert tomb(@a, id)[:acked]
    @a.exec("INSERT INTO app.parents (id, name) VALUES ('#{id}', 'restored')")
    @a.exec("DELETE FROM app.parents WHERE id = '#{id}'")
    assert_equal({ origin: @a.origin, seq: head(@a), acked: false, fence: nil }, tomb(@a, id))
  end

  test 'a dropped table\'s row: its tombstones at once, the row and its functions once the log no longer holds its changes; its number never given again' do
    parent = @a.value("INSERT INTO app.parents (name) VALUES ('p') RETURNING id")
    kid = @a.value("INSERT INTO app.children (parent_id, name) VALUES ('#{parent}', 'k') RETURNING id")
    @a.exec("DELETE FROM app.children WHERE id = '#{kid}'")
    num = @a.value("SELECT num FROM admin.vs_tables WHERE name = 'app.children'").to_i
    @a.exec("SET vs.capture = 'off'; DROP TABLE app.children; RESET vs.capture")
    assert_equal 0, R::Node.prune_tables!(@a.sql), 'its changes still in the log'
    assert_equal 0, @a.value("SELECT count(*) FROM admin.vs_tombstones WHERE tbl = #{num}").to_i
    @a.exec("DELETE FROM admin.vs_changes WHERE tbl = #{num}") # (as the log's prune does, after the keep)
    assert_equal 1, R::Node.prune_tables!(@a.sql)
    assert_nil @a.value("SELECT num FROM admin.vs_tables WHERE num = #{num}")
    assert_equal 0, @a.value("SELECT count(*) FROM pg_proc WHERE proname IN ('vs_capture_#{num}', 'vs_log_#{num}')").to_i
    top = @a.value('SELECT max(num) FROM admin.vs_tables').to_i
    @a.exec("SET vs.capture = 'off'; CREATE TABLE app.extras (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text); RESET vs.capture")
    R.attach_all!(@a.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    assert_operator @a.value("SELECT num FROM admin.vs_tables WHERE name = 'app.extras'").to_i, :>, [ num, top ].max
  end

  test 'a dropped table\'s held changes: gone with its tombstones (found by the soak: a change held for a row whose insert a sender, its table dropped first, left out waited for good)' do
    kid = SecureRandom.uuid
    @a.exec("INSERT INTO admin.vs_held (origin, seq, tbl, id, op, v, b, vals, reason) VALUES (#{@b.origin}, 1, 'app.children', '#{kid}', 'U', 2, 1, '{\"name\": \"y\"}', 'waiting')")
    @a.exec("INSERT INTO admin.vs_held (origin, seq, tbl, id, op, v, b, vals, reason) VALUES (#{@b.origin}, 1, 'app.parents', '#{SecureRandom.uuid}', 'U', 2, 1, '{\"name\": \"y\"}', 'waiting')")
    R::Node.prune_tables!(@a.sql)
    assert_equal 2, @a.value('SELECT count(*) FROM admin.vs_held').to_i, 'the table still here: kept'
    @a.exec("SET vs.capture = 'off'; DROP TABLE app.children; RESET vs.capture")
    R::Node.prune_tables!(@a.sql)
    assert_equal %w[app.parents], @a.sql.select_values('SELECT tbl FROM admin.vs_held')
  end

  test 'a job\'s change held past the keep for a row pruned here (finished): dropped; younger, or its row here, kept' do
    gone = SecureRandom.uuid
    young = SecureRandom.uuid
    here = @a.value("INSERT INTO admin.vs_jobs (id, job_class, data, kind, state) VALUES (gen_random_uuid(), 'X', '{}', 'any', 'pending') RETURNING id")
    insert = ->(id, ago) { @a.exec("INSERT INTO admin.vs_held (origin, seq, tbl, id, op, v, vals, reason, created_at) VALUES (#{@c.origin}, 1, 'admin.vs_jobs', '#{id}', 'U', 1, '{}', 'waiting', now() - interval '#{ago} seconds')") }
    insert.(gone, KEEP + 60)
    insert.(young, 60)
    insert.(here, KEEP + 60)
    R::Node.prune!(@a.sql, keep_seconds: KEEP)
    assert_equal [ here, young ].sort, @a.sql.select_values("SELECT id::text FROM admin.vs_held WHERE tbl = 'admin.vs_jobs'").sort
  end
end
