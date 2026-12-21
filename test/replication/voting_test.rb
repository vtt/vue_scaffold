require 'test_helper'
require_relative 'harness'

# Routing to one primary, phase 1 (docs/design/replication-routing.md): three
# nodes' replicators vote (Voting, short timings), choose the first in
# priority, switch when it's cut off and go back when it's fit again; never
# two nodes exclusive on different primaries.
class VotingTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication

  SETTINGS = { mode: 'primary', lease: '2s', switch_after: '3s', lock_max: '1s', failback_after: '4s' }.freeze

  setup do
    @nodes = H.build(3)
    @a, @b, @c = @nodes
  end

  teardown do
    @monitor&.kill
    @votings&.each(&:stop)
    @threads&.each { |t| t.join(10) }
    H.teardown(@nodes)
  end

  def start(settings = SETTINGS)
    @votings = @nodes.map { |node| R::Voting.new(node.conninfo, R::Routing::Settings.new(settings)) }
    @threads = @votings.map { |v| Thread.new { v.run } }
  end

  def state(node) = node.rows('SELECT vote, coalesce(exclusive_until > now(), false) FROM admin.vs_state').first.then { |v, x| [ v&.to_i, x == 't' || x == true ] }

  def wait_for(what, seconds = 20)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "#{what}: not within #{seconds}s (#{@nodes.map { |n| [ n.name, state(n) ] }.inspect})" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.2
    end
  end

  # every 0.1 s: the nodes exclusive now all on one primary (§5.1)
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

  # what b and c know of a's address: none they can reach (a cut off from
  # them), or its own again; membership written past capture (not replicated)
  def cut_off_a(cut)
    [ @b, @c ].each do |node|
      node.exec("SET vs.capture = 'off'")
      info = cut ? @a.conninfo.sub(/dbname=\S+/, 'dbname=vs_nowhere') : @a.conninfo
      node.exec("UPDATE admin.vs_nodes SET conninfo = #{node.sql.quote(info)} WHERE origin = #{@a.origin}")
      node.exec('RESET vs.capture')
    end
  end

  test 'a vote is a promise for a lease; a withdrawn one is answered as none' do
    epoch = @a.value('SELECT epoch FROM admin.vs_state')
    @a.exec("UPDATE admin.vs_state SET vote = #{@a.origin}, routing = 'primary:x'")
    answer = JSON.parse(@a.sql.exec_params('SELECT admin.vs_vote($1::uuid)', [ epoch ]).getvalue(0, 0))
    assert_equal [ 'active', @a.origin, @a.origin, 'primary:x', false ], answer.values_at('status', 'origin', 'vote', 'routing', 'catching')
    assert @a.value('SELECT vote_read_at IS NOT NULL FROM admin.vs_state') == 't'
    @a.exec('UPDATE admin.vs_state SET vote_withdrawn_at = now(), vote_read_at = NULL')
    assert_nil JSON.parse(@a.sql.exec_params('SELECT admin.vs_vote($1::uuid)', [ epoch ]).getvalue(0, 0))['vote']
    assert_equal 'f', @a.value('SELECT vote_read_at IS NOT NULL FROM admin.vs_state') # (nothing promised)
    other = JSON.parse(@a.sql.exec_params('SELECT admin.vs_vote($1::uuid)', [ SecureRandom.uuid ]).getvalue(0, 0))
    assert_equal [ 'epoch', nil ], other.values_at('status', 'vote')
  end

  test 'the first in priority chosen; cut off: the others switch, it stays alone and not exclusive; back: failback' do
    monitor!
    start
    wait_for('all on a, exclusive') { @nodes.all? { |n| state(n) == [ @a.origin, true ] } }
    report = R::Health.report(@b.sql)
    assert_equal({ mode: 'primary', primary: 'a', exclusive: true }, report[:routing].slice(:mode, :primary, :exclusive))
    assert_equal({ 'a' => 'a', 'c' => 'a' }, report[:routing][:votes])
    assert_equal 'active', report[:status]

    cut_off_a(true)
    wait_for('b and c on b, exclusive') { [ @b, @c ].all? { |n| state(n) == [ @b.origin, true ] } }
    assert_equal [ @a.origin, false ], state(@a) # (a still reaches b and c: backs itself, alone)
    assert R::Routing.state(@a.sql)[:disagree_since]

    cut_off_a(false)
    wait_for('back on a, exclusive') { @nodes.all? { |n| state(n) == [ @a.origin, true ] } }
    assert_empty @violations, 'two nodes exclusive on different primaries'
    assert @votings.all? { |v| v.errors.empty? }, @votings.flat_map { |v| Array.new(v.errors.size) { v.errors.pop } }.map(&:message).inspect
  end

  test 'routing settings apart: no node votes, and the alert names the peer' do
    @votings = @nodes.each_with_index.map do |node, i|
      R::Voting.new(node.conninfo, R::Routing::Settings.new(SETTINGS.merge(priority: i.zero? ? %w[b a c] : %w[a b c])))
    end
    @threads = @votings.map { |v| Thread.new { v.run } }
    wait_for('the votes read') { R::Routing.votes(@b.sql).size == 2 }
    sleep 1
    assert(@nodes.all? { |n| state(n) == [ nil, false ] })
    alerts = R::Alerts.current(@b.sql)
    assert_match(/a's routing settings differ/, alerts['routing_settings:a'])
    assert_nil alerts['routing_settings:c']
  end

  test 'local mode: the digest recorded, no vote held' do
    start(mode: 'local')
    wait_for('the digest') { @nodes.all? { |n| n.value('SELECT routing FROM admin.vs_state').to_s.start_with?('local:') } }
    assert(@nodes.all? { |n| state(n) == [ nil, false ] })
    assert_nil R::Health.report(@a.sql).dig(:routing, :primary)
  end
end
