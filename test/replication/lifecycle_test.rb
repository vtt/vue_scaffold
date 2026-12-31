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

  test 'keep is at least 3 days, wherever it is given' do
    [ -> { VueScaffold::Replication::Settings.new('node' => 'a', 'address' => '10.0.0.1', 'keep' => '2d') },
      -> { VueScaffold::Replication::Replicator.new(@a.conninfo, keep_seconds: 86_400) },
      -> { H.join(H.copy(@a, 'd'), @a, keep_seconds: 3600) } ].each do |make|
      assert_match(/under 3 days/, assert_raises(ArgumentError) { make.call }.message)
    end
    assert_equal 3 * 86_400, VueScaffold::Replication::Settings.new('node' => 'a', 'address' => '10.0.0.1', 'keep' => '3d').keep_seconds
  ensure
    H.drop("#{H::PREFIX}_d")
  end

  test 'a copy older than keep is refused' do
    d = H.copy(@a, 'd')
    @nodes << d
    d.exec("UPDATE admin.vs_transactions SET at = at - interval '8 days'")
    error = assert_raises(ArgumentError) { H.join(d, @a, keep_seconds: 7 * 86_400) }
    assert_match(/too old to join with keep at/, error.message)
  end

  # Found by the soak test: the age was checked once, at the start; a join
  # that then waited (nodes out of reach) completed with a copy past keep.
  test 'a copy that ages past keep while its join waits is refused' do
    d = H.copy(@a, 'd')
    @nodes << d
    unreachable = ->(info) { info.include?("#{H::PREFIX}_c") ? raise(PG::ConnectionBad, 'c restarting') : VueScaffold::Replication::Sql.connect(info) }
    aged = ->(_) { d.exec("UPDATE admin.vs_transactions SET at = at - interval '2 days'") }  # (time passing)
    seed = VueScaffold::Replication::Sql.connect(@a.conninfo)
    error = assert_raises(ArgumentError) do
      N.join!(d.sql, node: 'd', seed: seed, conninfo: d.conninfo, keep_seconds: 3 * 86_400, connect: unreachable, confirm: 60,
                     wait: 30, retry_every: 0.1, on_wait: aged)
    end
    assert_match(/too old to join/, error.message)
    assert_nil @a.value("SELECT origin FROM admin.vs_nodes WHERE node = 'd'"), 'nothing registered'
  ensure
    seed&.close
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

  # Found by the soak test: a's hello to b waited on a stalled link while c
  # relayed a's newer transactions to b; b, comparing with the head a read
  # before, took a for restored and a stopped itself.
  test 'a hello whose head went stale on the way (the peer took more by a relay) does not stop the node' do
    insert_parent(@a, 'one')
    H.deliver(@a, @b)
    peer = VueScaffold::Replication::Sql.connect(@b.conninfo)
    relayed = false
    a, b = @a, @b
    lifecycle = self
    peer.define_singleton_method(:exec_params) do |*args|
      unless relayed # (a's head read: a commits more, which reaches b by a relay before this hello does)
        relayed = true
        lifecycle.insert_parent(a, 'two')
        H.deliver(a, b)
      end
      super(*args)
    end
    sender = VueScaffold::Replication::Sender.new(@a.sql, peer, peer_origin: @b.origin)
    assert_equal 'active', sender.hello!['status']
    assert_equal 'active', N.state(@a.sql)[:state]
  ensure
    peer&.close
  end

  test 'a peer holding less than it acknowledged gets nothing more' do
    insert_parent(@a, 'one')
    H.deliver(@a, @b)
    @b.exec("UPDATE admin.vs_positions SET seq = 0 WHERE origin = #{@a.origin}")
    error = assert_raises(VueScaffold::Replication::Refused) { hello(@a, @b) }
    assert_equal 'peer_restored', error.status
  end

  # Its lost database's backend had the jobs it was running: gone with it.
  test 'a node rejoining under its name gives back the jobs its lost database was running' do
    id = SecureRandom.uuid
    @a.exec("INSERT INTO admin.vs_jobs (id, job_class, data, kind, state, node, started_at) VALUES ('#{id}', 'X', '{}', 'any', 'running', 'c', now())")
    H.deliver(@a, @b)
    fresh = H.join(H.copy(@b, 'c2'), @a, as: 'c')
    assert_equal [ [ 'pending', nil ] ], fresh.rows("SELECT state, node FROM admin.vs_jobs WHERE id = '#{id}'")
  ensure
    @nodes << fresh if fresh
  end

  # The copy is the whole database: the seed's own local job queue too.
  test 'a new node made from a copy starts with the job backend\'s queue empty; the seed keeps its own' do
    @b.exec(<<~SQL)
      CREATE SCHEMA skiplock;
      CREATE TABLE skiplock.jobs (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), job_class text);
      CREATE TABLE skiplock.workers (id uuid PRIMARY KEY DEFAULT gen_random_uuid());
      INSERT INTO skiplock.jobs (job_class) VALUES ('Email::OutboundJob'), ('Email::OutboundJob');
      INSERT INTO skiplock.workers DEFAULT VALUES;
    SQL
    copy = H.copy(@b, 'd')
    @nodes << copy
    seed = VueScaffold::Replication::Sql.connect(@a.conninfo)
    state = N.join!(copy.sql, node: 'd', seed: seed, conninfo: copy.conninfo, connect: false)
    assert_equal({ 'skiplock.jobs' => 2, 'skiplock.workers' => 1 }, state[:cleared_jobs])
    assert_equal [ '0', '0' ], [ copy.value('SELECT count(*) FROM skiplock.jobs'), copy.value('SELECT count(*) FROM skiplock.workers') ]
    assert_equal '2', @b.value('SELECT count(*) FROM skiplock.jobs')
  ensure
    seed&.close
  end

  # A copy brings the data as it stands, not the history (COPY_SKIP_DATA: a
  # dump leaves the log's rows out; a whole copy brings them): the joined
  # node's log is cleared and marked pruned where the copy stood, so it never
  # relays what it doesn't hold; whoever lacks an older change gets it from
  # a node that logged it. Before: every copy carried the whole log (keep's
  # days of it), and a rejoin under load outgrew the soak's wait.
  test "a joined node starts without the copy's history, relays none of it, and converges" do
    late = insert_parent(@a, 'before the copy, not yet at c')
    H.deliver(@a, @b)                                                                           # (b has it, c doesn't)
    copy = H.copy(@b, 'd')
    @nodes << copy
    copy.exec("BEGIN; SET LOCAL vs.capture = 'off'; TRUNCATE admin.vs_changes; COMMIT")        # (as a dump leaving out its rows)
    a_head = copy.value("SELECT max(seq) FROM admin.vs_transactions WHERE origin = #{@a.origin}").to_i
    H.join(copy, @b)
    assert_equal %w[0 0], [ copy.value('SELECT count(*) FROM admin.vs_transactions'), copy.value('SELECT count(*) FROM admin.vs_changes') ]
    assert_equal a_head.to_s, copy.value("SELECT seq FROM admin.vs_pruned WHERE origin = #{@a.origin}")
    assert_equal copy.rows('SELECT origin, seq FROM admin.vs_positions ORDER BY origin'), copy.rows('SELECT origin, seq FROM admin.vs_pruned ORDER BY origin')
    assert_equal '0', copy.value('SELECT count(*) FROM admin.vs_hook_positions')
    H.sync([ @a, @b, copy ])                                                                     # (the registration reaches a)
    assert_equal 0, H.deliver(copy, @c)                                                          # (a's change before the copy: not relayed from d)
    assert_nil @c.value("SELECT name FROM app.parents WHERE id = '#{late}'")
    insert_parent(copy, "d's own")
    insert_parent(@c, "c's own")
    H.sync(@nodes)
    assert_equal 'before the copy, not yet at c', @c.value("SELECT name FROM app.parents WHERE id = '#{late}'") # (from a or b, which logged it)
    assert_equal [ H.snapshot(@a) ] * 3, [ @b, @c, copy ].map { |node| H.snapshot(node) }
  end

  # The copy's counter was its source's: the new origin's first transaction
  # was numbered after it, and a count of what a peer lacked of it was off by
  # as much (§15: catching up).
  test 'a joined node numbers its own transactions from 1' do
    insert_parent(@a, 'more') # (a's counter past its first)
    copy = H.copy(@a, 'd')
    @nodes << copy
    seed = VueScaffold::Replication::Sql.connect(@a.conninfo)
    N.join!(copy.sql, node: 'd', seed: seed, conninfo: copy.conninfo, connect: false)
    copy.origin = N.state(copy.sql)[:origin]
    insert_parent(copy, 'first')
    assert_equal '1', copy.value("SELECT max(seq) FROM admin.vs_transactions WHERE origin = #{copy.origin}")
  ensure
    seed&.close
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

  test 'draining a node before removing it: every other node holds all it wrote, each asked; unreachable or behind: refused, saying who' do
    connect = ->(info) { VueScaffold::Replication::Sql.connect(info) }
    insert_parent(@c, 'written on c')
    H.deliver(@c, @a)
    said = []
    error = assert_raises(VueScaffold::Replication::Refused) { N.drain!(@a.sql, 'c', connect: connect, wait: 0, on_wait: ->(m) { said << m }) }
    assert_equal 'draining', error.status
    assert_match(/c not drained: b lacks \d+/, error.message)
    refute_match(/a lacks/, error.message)
    # asked from c itself too (its own head, the others by hello)
    assert_match(/b lacks \d+/, assert_raises(VueScaffold::Replication::Refused) { N.drain!(@c.sql, 'c', connect: connect, wait: 0) }.message)
    # waits (on_wait told why) until delivered
    waiter = Thread.new { N.drain!(@a.sql, 'c', connect: connect, wait: 30, poll: 0.2, on_wait: ->(m) { said << m }) }
    sleep 0.5
    H.deliver(@c, @b)
    assert waiter.value
    assert_match(/b lacks \d+/, said.first)
    N.remove!(@a.sql, 'c')
    assert_raises(ArgumentError) { N.drain!(@a.sql, 'c', connect: connect) }
    unreachable = ->(_) { raise PG::ConnectionBad, 'could not connect' }
    assert_match(/b not drained: b can't be reached .*remove it without draining/, assert_raises(VueScaffold::Replication::Refused) { N.drain!(@a.sql, 'b', connect: unreachable, wait: 0) }.message)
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

  # Skipped cron slots (a later slot of their class ran) used to stay for
  # good: finished jobs go after keep, whatever ended them; a pending or
  # running one, and any newer than keep, stays
  test 'finished replicated jobs go after keep: done, failed and skipped; never pending or running, nor a newer one' do
    rows = { 'done' => 7200, 'failed' => 7200, 'skipped' => 7200, 'pending' => 7200, 'running' => 7200, 'recent' => 60 }.to_h do |name, age|
      id = SecureRandom.uuid
      state = name == 'recent' ? 'skipped' : name
      finished = %w[pending running].include?(state) ? 'NULL' : "now() - interval '#{age} seconds'"
      @a.exec("INSERT INTO admin.vs_jobs (id, job_class, data, kind, state, finished_at, created_at) VALUES ('#{id}', 'X', '{}', 'any', '#{state}', #{finished}, now() - interval '#{age} seconds')")
      [ name, id ]
    end
    N.prune!(@a.sql, keep_seconds: 3600)
    left = @a.rows('SELECT id FROM admin.vs_jobs').flatten
    assert_equal %w[pending recent running], rows.select { |_, id| left.include?(id) }.keys.sort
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

  # Found by the soak test (rejoins under load, keep 120 s): a pruned what every
  # node it knew of had, while a node joined from a copy that lacked some of it
  # (taken just before). Sent the next transactions a still held, the new node
  # took them and skipped the pruned ones for good: a delete among them never
  # reached it. Now a refuses (the pruned horizon), and the new node gets what
  # it lacks from a node that still holds it (c, relayed).
  test 'a node behind what was pruned is not sent past the gap; it gets it from a node that has it' do
    doomed = insert_parent(@a, 'doomed')
    H.sync(@nodes)
    d = H.copy(@c, 'd')                                                     # the copy: before the delete
    @a.exec("DELETE FROM app.parents WHERE id = '#{doomed}'")
    insert_parent(@a, 'later')
    H.sync(@nodes)
    N.prune!(@a.sql, keep_seconds: 0)                                       # a's log: its latest only
    assert_operator @a.value("SELECT seq FROM admin.vs_pruned WHERE origin = #{@a.origin}").to_i, :>, 0
    H.join(d, @c)
    @nodes << d
    error = assert_raises(VueScaffold::Replication::Refused) { H.deliver(@a, d) }
    assert_equal 'pruned', error.status
    assert_equal 1, d.value("SELECT count(*) FROM app.parents WHERE id = '#{doomed}'").to_i, 'nothing skipped: d still waits for the delete'
    H.deliver(@c, d, relay_after: 0)
    H.deliver(@a, d)
    assert_equal 0, d.value("SELECT count(*) FROM app.parents WHERE id = '#{doomed}'").to_i
    assert_equal H.snapshot(@a), H.snapshot(d)
  end

  # The receiver's own check: a sender whose record of the peer is ahead of
  # what the peer holds (its database replaced since) is told to resume from
  # where the peer is, instead of the peer skipping what's between.
  test "a batch that would skip what the peer lacks is refused by the peer: resumed from where it is" do
    insert_parent(@a, 'one')
    H.sync(@nodes)
    held = @c.value("SELECT seq FROM admin.vs_positions WHERE origin = #{@a.origin}").to_i
    first = insert_parent(@a, 'two')
    insert_parent(@a, 'three')
    peer = VueScaffold::Replication::Sql.connect(@c.conninfo)
    sender = VueScaffold::Replication::Sender.new(@a.sql, peer, peer_origin: @c.origin)
    sender.hello!
    head = @a.value("SELECT max(seq) FROM admin.vs_transactions WHERE origin = #{@a.origin}").to_i
    @a.exec("UPDATE admin.vs_peer_positions SET seq = #{head - 1} WHERE peer = #{@c.origin} AND origin = #{@a.origin}") # (out of date)
    sender.deliver!
    assert_equal 1, @c.value("SELECT count(*) FROM app.parents WHERE id = '#{first}'").to_i, 'the skipped transaction came too'
    assert_operator @c.value("SELECT seq FROM admin.vs_positions WHERE origin = #{@a.origin}").to_i, :>, held
    assert_equal H.snapshot(@a), H.snapshot(@c)
  ensure
    peer&.close
  end

  # Joins one at a time by agreement (§12.2): found by the soak test, where
  # two joins a minute apart through two seeds were given one origin, and a
  # registration made on a seed replaced soon after was lost.
  def connect = ->(info) { VueScaffold::Replication::Sql.connect(info) }

  test 'a join needs every active node to hold the same membership' do
    N.remove!(@b.sql, 'c')                                                   # a removal not yet everywhere
    error = assert_raises(VueScaffold::Replication::Refused) { H.join(H.copy(@a, 'd'), @a, connect: connect) }
    assert_equal 'membership', error.status
    assert_match(/b differ/, error.message)
    assert_nil @a.value("SELECT origin FROM admin.vs_nodes WHERE node = 'd'"), 'nothing registered'
    live = [ @a, @b ]
    H.sync(live)
    d = H.join(H.copy(@a, 'd'), @a, connect: connect, poll: -> { H.sync(live) })
    @nodes << d
    live.each { |n| assert_equal d.origin.to_s, n.value("SELECT origin FROM admin.vs_nodes WHERE node = 'd' AND state = 'active'"), n.name }
  end

  test 'a join needs every active node reachable' do
    @a.exec("UPDATE admin.vs_nodes SET conninfo = 'host=127.0.0.1 port=1 dbname=nowhere connect_timeout=1' WHERE node = 'c'")
    error = assert_raises(VueScaffold::Replication::Refused) { H.join(H.copy(@a, 'd'), @a, connect: connect) }
    assert_equal 'membership', error.status
    assert_match(/c can't be reached/, error.message)
    assert_nil @a.value("SELECT origin FROM admin.vs_nodes WHERE node = 'd'"), 'nothing registered'
  ensure
    H.drop("#{H::PREFIX}_d")
  end

  # Nodes restarting while a node joins: it waits for them (WAIT), saying
  # why, and joins once every one answers and agrees; past the wait, refused.
  test 'a join waits for nodes to come back, then joins; past its wait, refused' do
    attempts = 0
    up_after = 3
    flaky = lambda do |info|
      raise PG::ConnectionBad, 'c restarting' if info.include?("#{H::PREFIX}_c") && attempts < up_after
      VueScaffold::Replication::Sql.connect(info)
    end
    said = []
    d = H.copy(@a, 'd')
    seed = VueScaffold::Replication::Sql.connect(@a.conninfo)
    state = N.join!(d.sql, node: 'd', seed: seed, conninfo: d.conninfo, connect: flaky, poll: -> { H.sync(@nodes) },
                           wait: 5, retry_every: 0.2, on_wait: ->(why) { attempts += 1; said << why })
    assert_equal 'd', state[:node]
    assert_equal up_after, said.size
    assert_match(/c can't be reached/, said.first)

    attempts = 0
    up_after = 1_000
    e = H.copy(@b, 'e')
    H.sync(@nodes)
    error = assert_raises(VueScaffold::Replication::Refused) do
      N.join!(e.sql, node: 'e', seed: seed, conninfo: e.conninfo, connect: flaky, wait: 1, retry_every: 0.2, on_wait: ->(_) { attempts += 1 })
    end
    assert_match(/c can't be reached/, error.message)
    assert_operator attempts, :>=, 3
    assert_equal 'b', e.value('SELECT node FROM admin.vs_state'), 'the copy is not made the node'
  ensure
    seed&.close
    [ d, e ].compact.each { |n| n.sql.close rescue nil }
    %w[d e].each { |n| H.drop("#{H::PREFIX}_#{n}") }
  end

  # A node (or the seed) out of reach after the registration: asked again
  # until it's back; out of reach for the whole wait: withdrawn, the copy not
  # made the node, and a join again later works.
  test 'a node out of reach while a join confirms: waited for; for too long, the join withdrawn and safe to repeat' do
    reach = { 'c' => false, 'a' => false }
    flaky = lambda do |info|
      down = reach.find { |name, up| !up && info.include?("#{H::PREFIX}_#{name}") }
      raise PG::ConnectionBad, "#{down.first} out of reach" if down
      VueScaffold::Replication::Sql.connect(info)
    end
    polls = 0
    d = H.copy(@a, 'd')                                                     # (copying ends a's connections)
    seed = Object.new # the seed's connection, out of reach while reach['a'] is false
    seed_sql = VueScaffold::Replication::Sql.connect(@a.conninfo)
    seed.define_singleton_method(:exec_params) { |*args| seed_sql.exec_params(*args) }
    seed.define_singleton_method(:select_value) do |sql|
      raise PG::ConnectionBad, 'the seed out of reach' if !reach['a'] && sql.include?('vs_membership') && polls.positive?
      seed_sql.select_value(sql)
    end
    reach['c'] = true
    poll = lambda do
      polls += 1
      reach['c'] = false if polls == 1                                       # c goes away after the check
      reach['c'] = reach['a'] = true if polls == 5                          # both back
      H.sync(@nodes)
    end
    state = N.join!(d.sql, node: 'd', seed: seed, conninfo: d.conninfo, connect: flaky, poll: poll, confirm: 60)
    assert_equal 'd', state[:node]
    assert_operator polls, :>=, 5, 'it waited for c and the seed'

    # out of reach for the whole wait: withdrawn
    e = H.copy(@b, 'e')
    reach['c'] = true
    H.sync(@nodes + [ d ])                                                   # (d holds the membership too)
    took = 0
    error = assert_raises(VueScaffold::Replication::Refused) do
      N.join!(e.sql, node: 'e', seed: seed_sql, conninfo: e.conninfo, connect: flaky, confirm: 3,
                     poll: -> { reach['c'] = false; took += 1; H.sync([ @a, @b, d ]); sleep 0.5 })
    end
    assert_equal 'membership', error.status
    assert_match(/didn't reach every node/, error.message)
    assert_equal 'b', e.value('SELECT node FROM admin.vs_state'), 'the copy is not made the node'
    assert_equal [ 'gone' ], @a.rows("SELECT state FROM admin.vs_nodes WHERE node = 'e'").flatten
    reach['c'] = true
    H.sync([ @a, @b, @c, d ])
    e = H.join(e, @a, connect: flaky, poll: -> { H.sync([ @a, @b, @c, d ]) })
    assert_equal [ %w[gone], %w[active] ], @c.rows("SELECT state FROM admin.vs_nodes WHERE node = 'e' ORDER BY origin")
  ensure
    seed_sql&.close
    [ d, e ].compact.each { |n| n.sql.close rescue nil }
    %w[d e].each { |n| H.drop("#{H::PREFIX}_#{n}") }
  end

  # Two joins at once through two seeds that haven't heard of each other: the
  # same origin, settled first-wins (§11.2): one joins, the other is refused.
  test 'two joins at the same moment through two seeds: one joins, the other is refused' do
    d = H.copy(@a, 'd')
    e = H.copy(@b, 'e')
    lock = Mutex.new
    registered = Queue.new
    threads = {}
    first_poll = lambda do |name|
      polled = false
      lambda do
        unless polled
          registered << name
          other = name == 'd' ? 'e' : 'd'                                   # both registered before any sync (or the other
          sleep 0.1 until registered.size >= 2 || threads[other]&.alive? == false # refused before it polled: it never will)
          polled = true
        end
        lock.synchronize { H.sync(@nodes) }
        sleep 0.2
      end
    end
    results = { 'd' => [ d, @a ], 'e' => [ e, @b ] }.map do |name, (copy, seed)|
      threads[name] = Thread.new do
        H.join(copy, seed, connect: connect, poll: first_poll.call(name), confirm: 60)
        [ name, :joined ]
      rescue VueScaffold::Replication::Refused => err
        [ name, err.status ]
      end
    end.map(&:value).to_h
    # (the other refused at once if the first registration already shows at a
    # node it asks before registering, membership; else origin_conflict)
    assert_equal 1, results.values.count(:joined), results.inspect
    assert_includes %w[origin_conflict membership], results.values.find { |status| status != :joined }.to_s, results.inspect
    winner = results.key(:joined)
    lock.synchronize { H.sync(@nodes) }
    @nodes.each do |n|
      assert_equal [ [ winner, 'active' ] ], n.rows("SELECT node, state FROM admin.vs_nodes WHERE origin = 4"), n.name
    end
  ensure
    [ d, e ].compact.each { |n| n.sql.close rescue nil }
    %w[d e].each { |n| H.drop("#{H::PREFIX}_#{n}") }
  end

  # Found by the soak test: b's database replaced by a copy of c (a rejoin
  # under way, b's address still an active member); a delivered there, the
  # copy took the batch, settled a unique clash and logged the delete as c,
  # with a number c had used: every other node skipped it, b differed for good.
  test 'a copy not yet joined at a peer\'s address: no node delivers to it, nor can call vs_apply as that node' do
    insert_parent(@a, 'before')
    H.sync(@nodes)
    copy = H.copy(@c, 'x')
    copy.sql.close
    @b.sql.close
    H.admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{@b.db}' AND pid <> pg_backend_pid()")
    H.admin.execute("DROP DATABASE #{@b.db}")
    H.admin.execute("CREATE DATABASE #{@b.db} TEMPLATE #{copy.db}")   # b's database: a copy of c's, being restored
    @b.sql = VueScaffold::Replication::Sql.connect(@b.conninfo)
    insert_parent(@a, 'during')
    error = assert_raises(VueScaffold::Replication::Refused) { H.deliver(@a, @b) }
    assert_equal 'copy', error.status
    epoch = @a.value('SELECT epoch FROM admin.vs_state')
    status = JSON.parse(@b.value("SELECT admin.vs_apply('#{epoch}', '{\"txs\": []}', '{}')"))['status']
    assert_equal 'copy', status
    assert_equal %w[before], @b.rows('SELECT name FROM app.parents ORDER BY name').flatten, 'nothing applied'
    H.join(@b, @a, as: 'b')                                                 # the rejoin finishes
    H.sync(@nodes)
    assert_equal H.snapshot(@a), H.snapshot(@b)
  ensure
    H.drop("#{H::PREFIX}_x")
  end
end
