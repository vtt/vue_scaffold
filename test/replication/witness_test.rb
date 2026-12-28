require 'test_helper'
require_relative 'harness'

# The witness (docs/design/replication-routing.md §10): two data nodes and a
# witness, so a split of one from the other leaves the side that holds the
# witness's vote with a majority (2 of 3); without it, a tie, neither side
# exclusive.
class WitnessTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  SETTINGS = R::Routing::Settings.new(lease: '4s', switch_after: '5s', lock_max: '1s', failback_after: '6s')
  WITNESS = "#{H::PREFIX}_w".freeze

  setup do
    @nodes = H.build(2)
    @a, @b = @nodes
    @epoch = @a.value('SELECT epoch FROM admin.vs_state')
    H.drop(WITNESS)
    H.admin.execute("CREATE DATABASE #{WITNESS}")
    @witness = R::Sql.connect(H.conninfo(WITNESS))
    R::Witness.install!(@witness, epoch: @epoch)
  end

  teardown do
    @monitor&.kill
    @votings&.each(&:stop)
    @threads&.each { |t| t.join(10) }
    @witness&.close
    H.teardown(@nodes)
    H.drop(WITNESS)
  end

  def register_witness
    R::Witness.register!(@a.sql, node: 'w', conninfo: H.conninfo(WITNESS))
    H.sync(@nodes) # (membership replicates)
    @w_origin = @b.value("SELECT origin FROM admin.vs_nodes WHERE node = 'w' AND state = 'witness'").to_i
  end

  def start
    @votings = @nodes.map { |node| R::Voting.new(node.conninfo, SETTINGS) }
    @threads = @votings.map { |v| Thread.new { v.run } }
  end

  def state(node) = node.rows('SELECT vote, coalesce(exclusive_until > now(), false) FROM admin.vs_state').first.then { |v, x| [ v&.to_i, x == 't' || x == true ] }

  def wait_for(what, seconds = 30)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "#{what}: not within #{seconds}s (#{@nodes.map { |n| [ n.name, state(n) ] }.inspect})" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.2
    end
  end

  def monitor!
    @violations = []
    conns = @nodes.map { |n| R::Sql.connect(n.conninfo) }
    @monitor = Thread.new do
      loop do
        exclusive = conns.map { |c| c.select_rows('SELECT vote, exclusive_until > clock_timestamp() FROM admin.vs_state').first }
                         .select { |_, x| x == 't' }.map(&:first).uniq
        @violations << exclusive if exclusive.size > 1
        sleep 0.1
      end
    ensure
      conns.each(&:close)
    end
  end

  # a and b out of each other's reach (each still reaching the witness)
  def split!
    [ [ @a, @b ], [ @b, @a ] ].each do |node, other|
      node.exec("SET vs.capture = 'off'")
      node.exec("UPDATE admin.vs_nodes SET conninfo = #{node.sql.quote(other.conninfo.sub(/dbname=\S+/, 'dbname=vs_nowhere'))} WHERE origin = #{other.origin}")
      node.exec('RESET vs.capture')
    end
  end

  def ask(primary, me, lease: 0.5) = R::Witness.ask(@witness, epoch: @epoch, primary: primary, me: me, lease: lease)

  test 'its vote: granted, renewed by the same primary, refused to another while live, granted once a lease unrenewed' do
    assert_equal [ 1, true ], ask(1, 1).values_at('vote', 'granted')
    assert_equal [ 1, false ], ask(2, 2).values_at('vote', 'granted')
    assert_equal [ 1, true ], ask(1, 2).values_at('vote', 'granted') # (anyone asking for the primary it backs renews it)
    assert_equal [ 1, false ], ask(nil, 2).values_at('vote', 'granted') # (only looking)
    sleep 0.6
    assert_equal [ 2, true ], ask(2, 2).values_at('vote', 'granted')
    assert_equal 'epoch', R::Witness.ask(@witness, epoch: SecureRandom.uuid, primary: 1, me: 1, lease: 0.5)['status']
  end

  test 'two nodes and a witness: one side of a split keeps a majority, the other not' do
    register_witness
    assert_equal [ [ @w_origin, 'w' ] ], R::Witness.all(@a.sql).map { |o, n, _| [ o, n ] }
    assert_empty R::Node.peers(@a.sql).select { |_, n, _| n == 'w' } # (never sent changes)
    monitor!
    start
    wait_for('both on a, exclusive') { @nodes.all? { |n| state(n) == [ @a.origin, true ] } }
    wait_for("the witness's vote recorded") { R::Routing.votes(@a.sql).dig(@w_origin, :node) == 'a' }
    assert R::Routing.votes(@a.sql)[@w_origin][:witness]

    split!
    wait_for('b on b, not exclusive') { state(@b) == [ @b.origin, false ] }
    # and stays so, read every 100 ms for 3 s: the witness keeps backing a,
    # renewed by a (one read at one moment passed while a lapsed for part of
    # every second, under a 2 s lease: found in CI)
    samples = Array.new(30) { sleep 0.1; [ state(@a), state(@b) ] }
    assert samples.all? { |a, _| a == [ @a.origin, true ] }, "a exclusive throughout (#{samples.count { |a, _| a[1] }} of 30 reads)"
    assert samples.all? { |_, b| b == [ @b.origin, false ] }, 'b never exclusive'
    assert_empty @violations, 'two nodes exclusive on different primaries'
  end

  test 'two nodes without a witness: a split is a tie, neither exclusive; the alert says so' do
    monitor!
    start
    wait_for('both on a, exclusive') { @nodes.all? { |n| state(n) == [ @a.origin, true ] } }
    assert_match(/2 voting members/, R::Alerts.current(@a.sql)['even_members'])
    split!
    wait_for('neither exclusive') { @nodes.none? { |n| state(n)[1] } }
    assert_empty @violations
  end

  test 'alerts: a witness not answering for 10 minutes; an odd count with it' do
    register_witness
    @a.exec("INSERT INTO admin.vs_peer_status (peer, vote, vote_at) VALUES (#{@w_origin}, #{@a.origin}, now() - interval '11 minutes')")
    @a.exec("UPDATE admin.vs_state SET routed_at = now(), routing = 'v1:x'") # (as its replicator writes them)
    alerts = R::Alerts.current(@a.sql)
    assert_match(/The witness w hasn't answered for 11/, alerts['witness_unreachable:w'])
    assert_nil alerts['even_members']
    assert_nil alerts['primary_settings:w']
  end
end
