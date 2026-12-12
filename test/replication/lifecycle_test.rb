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
end
