require 'test_helper'
require_relative 'harness'

# Phase 2 (docs/design/replication.md §3.1, §7.6, §12): membership, joining
# from a copy, restores stopped, rejoin, reset, remove, pruning.
class ReplicationLifecycleTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  N = VueScaffold::Replication::Node

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) }

  def insert_parent(node, name) = node.value("INSERT INTO app.parents (name) VALUES (#{node.sql.quote(name)}) RETURNING id")

  def hello(from, to)
    peer = VueScaffold::Replication::Sql.connect(to.conninfo)
    VueScaffold::Replication::Sender.new(from.sql, peer, peer_origin: to.origin).hello!
  ensure
    peer&.close
  end

  test 'every node learns every other through replicated membership' do
    @nodes.each do |node|
      assert_equal [ [ '1', 'a' ], [ '2', 'b' ], [ '3', 'c' ] ], node.rows("SELECT origin, node FROM admin.vs_nodes WHERE state = 'active' ORDER BY origin"), node.name
    end
  end

  test 'a new node from a copy of any node receives only what came after the copy' do
    insert_parent(@a, 'before')
    H.sync(@nodes)
    d = H.join(H.copy(@b, 'd'), @a)
    @nodes << d
    assert_equal 4, d.origin
    insert_parent(@c, 'after')
    H.sync(@nodes)
    @nodes.each { |node| assert_equal %w[after before], node.rows('SELECT name FROM app.parents ORDER BY name').flatten, node.name }
    assert_equal H.snapshot(@a), H.snapshot(d)
    assert_equal '4', @c.value("SELECT count(*) FROM admin.vs_nodes WHERE state = 'active'"), 'c learned of d through a'
  end

  test 'a copy older than keep is refused' do
    d = H.copy(@a, 'd')
    @nodes << d
    d.exec("UPDATE admin.vs_transactions SET at = at - interval '8 days'")
    error = assert_raises(ArgumentError) { H.join(d, @a, keep_seconds: 7 * 86_400) }
    assert_match(/older than keep/, error.message)
  end

  test 'a database restored or moved is stopped from writing until confirmed' do
    assert_equal 'active', N.check!(@a.sql)
    @a.exec('UPDATE admin.vs_state SET system_identifier = 1')
    assert_equal 'stopped', N.check!(@a.sql)
    assert_raises(PG::Error) { insert_parent(@a, 'refused') }
    N.confirm!(@a.sql)
    insert_parent(@a, 'accepted')
  end

  test 'a node restored from a backup is stopped when a peer holds more of it than it does' do
    insert_parent(@a, 'one')
    insert_parent(@a, 'two')
    H.deliver(@a, @b)
    # as if a's database were last night's: its last transaction is gone
    last = @a.value("SELECT max(seq) FROM admin.vs_transactions WHERE origin = #{@a.origin}")
    @a.exec("DELETE FROM admin.vs_transactions WHERE origin = #{@a.origin} AND seq = #{last}")
    error = assert_raises(VueScaffold::Replication::Refused) { hello(@a, @b) }
    assert_equal 'restored', error.status
    assert_equal 'stopped', N.state(@a.sql)[:state]
    assert_match(/restored from a backup/, N.state(@a.sql)[:reason])
  end

  test 'a peer holding less than it acknowledged gets nothing more' do
    insert_parent(@a, 'one')
    H.deliver(@a, @b)
    @b.exec("UPDATE admin.vs_positions SET seq = 0 WHERE origin = #{@a.origin}")
    error = assert_raises(VueScaffold::Replication::Refused) { hello(@a, @b) }
    assert_equal 'peer_restored', error.status
  end

  test 'a node rejoining under its name takes a new origin; its old one is gone everywhere' do
    old = @c.origin
    fresh = H.join(H.copy(@b, 'c2'), @a, as: 'c')
    @nodes << fresh
    H.sync(@nodes - [ @c ])
    assert_equal [ [ old.to_s, 'gone' ], [ fresh.origin.to_s, 'active' ] ], @b.rows("SELECT origin, state FROM admin.vs_nodes WHERE node = 'c' ORDER BY origin")
    error = assert_raises(VueScaffold::Replication::Refused) { hello(@c, @b) }
    assert_equal 'gone', error.status
  end

  test 'every node lost: a reset starts a new epoch, and nodes of the old one are refused' do
    N.reset!(@a.sql)
    assert_equal [ [ '1', 'a' ] ], @a.rows('SELECT origin, node FROM admin.vs_nodes ORDER BY origin')
    error = assert_raises(VueScaffold::Replication::Refused) { hello(@b, @a) }
    assert_equal 'epoch', error.status
    insert_parent(@a, 'after the reset')
  end

  test 'a removed node is gone everywhere and refused' do
    N.remove!(@a.sql, 'c')
    H.sync([ @a, @b ])
    assert_equal 'gone', @b.value("SELECT state FROM admin.vs_nodes WHERE node = 'c'")
    error = assert_raises(VueScaffold::Replication::Refused) { hello(@c, @b) }
    assert_equal 'gone', error.status
  end

  test 'pruning keeps what a node still lacks and each origin\'s latest' do
    3.times { |i| insert_parent(@a, "p#{i}") }
    H.sync(@nodes)
    head = @a.value("SELECT max(seq) FROM admin.vs_transactions WHERE origin = #{@a.origin}").to_i
    # a's record of c: c has all but a's last two
    @a.exec("UPDATE admin.vs_peer_positions SET seq = #{head - 2} WHERE peer = #{@c.origin} AND origin = #{@a.origin}")
    N.prune!(@a.sql, keep_seconds: 0)
    assert_equal [ head - 1, head ], @a.rows("SELECT seq FROM admin.vs_transactions WHERE origin = #{@a.origin} ORDER BY seq").flatten.map(&:to_i), 'what c lacks is kept'
    @a.exec("UPDATE admin.vs_peer_positions SET seq = #{head} WHERE peer = #{@c.origin} AND origin = #{@a.origin}")
    N.prune!(@a.sql, keep_seconds: 0)
    assert_equal [ head ], @a.rows("SELECT seq FROM admin.vs_transactions WHERE origin = #{@a.origin}").flatten.map(&:to_i), 'the latest stays'
    assert_equal 0, @a.value('SELECT count(*) FROM admin.vs_changes c WHERE NOT EXISTS (SELECT 1 FROM admin.vs_transactions t WHERE t.origin = c.origin AND t.xid = c.xid)').to_i
    # what isn't older than keep stays, whoever has it
    insert_parent(@a, 'new')
    H.sync(@nodes)
    assert_equal 0, N.prune!(@a.sql, keep_seconds: 3600)
  end

  # Found while writing the soak test's lifecycle scenarios: a node's database
  # dropped and re-created from a dump on the same server keeps its system and
  # timeline, so only the peers could notice, at their next contact. Writes
  # before then reused the node's transaction numbers, and a peer lagging
  # behind the backup took them (b), while one ahead had the originals (c):
  # b and c apart for good. The database's own OID is part of the identity
  # now: the restored database refuses its first write.
  test 'a dump restored in place on the same server refuses writes before any peer is told' do
    write = ->(name) { @a.exec("INSERT INTO app.parents (name) VALUES ('#{name}')") }
    write.('t1')
    write.('t2')
    backup = H.copy(@a, 'bak')
    backup.sql.close
    write.('t3')
    H.deliver(@a, @b)                                       # b: a's up to t3
    %w[t4 t5 t6].each(&write)
    H.deliver(@a, @c)                                       # c: a's up to t6
    @a.sql.close
    H.admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{@a.db}' AND pid <> pg_backend_pid()")
    H.admin.execute("DROP DATABASE #{@a.db}")
    H.admin.execute("CREATE DATABASE #{@a.db} TEMPLATE #{backup.db}") # the backup, restored in place
    @a.sql = VueScaffold::Replication::Sql.connect(@a.conninfo)
    error = assert_raises(PG::Error) { write.('written on the restored copy') }
    assert_equal 'VS503', error.result.error_field(PG::Result::PG_DIAG_SQLSTATE)
    assert_equal 'stopped', VueScaffold::Replication::Node.check!(@a.sql)
    2.times { [ [ @c, @b ], [ @b, @c ] ].each { |from, to| H.deliver(from, to, relay_after: 0) } } # (a's, relayed between them)
    assert_equal H.snapshot(@c), H.snapshot(@b)
  ensure
    H.drop("#{H::PREFIX}_bak")
  end

  # Found by the soak test: a node rejoined through c (origin 4, registered on
  # c after its copy was taken), then another through it: it didn't yet know
  # 4 was taken, its own, and gave it out again.
  test 'a seed that joined lately gives out an origin above its own' do
    x = H.join(H.copy(@c, 'x'), @c, as: 'x')
    y = H.join(H.copy(x, 'y'), x, as: 'y')
    assert_equal 4, x.origin
    assert_equal 5, y.origin
  ensure
    [ x, y ].compact.each { |n| n.sql.close rescue nil }
    %w[x y].each { |n| H.drop("#{H::PREFIX}_#{n}") }
  end

  test 'two nodes with one origin: both stop at their first contact' do
    x = H.join(H.copy(@c, 'x'), @c, as: 'x')
    y = H.join(H.copy(@b, 'y'), @b, as: 'y')
    y.sql.execute("UPDATE admin.vs_state SET origin = #{x.origin}") # (two joins at once through two seeds)
    error = assert_raises(VueScaffold::Replication::Refused) { H.deliver(x, y) }
    assert_equal 'origin_conflict', error.status
    assert_raises(VueScaffold::Replication::Refused) { H.deliver(y, x) } # (each stops itself, at its own hello)
    assert_equal %w[stopped stopped], [ x, y ].map { |n| n.value('SELECT state FROM admin.vs_state') }
  ensure
    [ x, y ].compact.each { |n| n.sql.close rescue nil }
    %w[x y].each { |n| H.drop("#{H::PREFIX}_#{n}") }
  end

  # Found by the soak test: while a node's database was being replaced (a copy
  # of a's restored, not yet joined), a said hello at its address, met its own
  # origin, and both stopped: a live node stopped by an ordinary rejoin.
  test "a copy of this node at a peer's address, not yet joined: nothing sent, nobody stops" do
    copy = H.copy(@a, 'x')
    copy.sql.close
    @b.sql.close
    H.admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{@b.db}' AND pid <> pg_backend_pid()")
    H.admin.execute("DROP DATABASE #{@b.db}")
    H.admin.execute("CREATE DATABASE #{@b.db} TEMPLATE #{copy.db}")   # b's database: a copy of a's, being restored
    @b.sql = VueScaffold::Replication::Sql.connect(@b.conninfo)
    error = assert_raises(VueScaffold::Replication::Refused) { H.deliver(@a, @b) }
    assert_equal 'copy', error.status
    assert_equal 'active', @a.value('SELECT state FROM admin.vs_state')
    H.join(@b, @c, as: 'b')                                                 # the rejoin finishes
    H.deliver(@a, @b)
  ensure
    H.drop("#{H::PREFIX}_x")
  end
end
