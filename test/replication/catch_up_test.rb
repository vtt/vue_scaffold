require 'test_helper'
require_relative 'harness'

# Catching up (§15): a node behind the peers it reached answers 503 on its
# health, so a load balancer keeps users on the others until it's current.
class ReplicationCatchUpTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  N = R::Node

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) }

  def write(node, count) = count.times { |i| node.exec("INSERT INTO app.parents (name) VALUES ('w#{i}')") }

  # from's sender says hello to `to`: its positions recorded, and its contact
  def reach(from, to)
    peer = R::Sql.connect(to.conninfo)
    R::Sender.new(from.sql, peer, peer_origin: to.origin).hello!
    R::Status.contact!(from.sql, to.origin)
  ensure
    peer&.close
  end

  def status(node) = R::Health.report(node.sql)[:status]

  test 'a node behind the peers it reached is catching up: health 503 until it holds what they hold' do
    started = Time.now - 1
    write(@a, 5)
    reach(@c, @a)
    reach(@c, @b)
    assert_equal [ true, 5 ], N.catch_up!(@c.sql, started_at: started, first: true, high: 3, low: 1)
    report = R::Health.report(@c.sql)
    assert_equal [ 'catching_up', 5 ], report.values_at(:status, :behind)
    assert_equal 'active', status(@a)
    H.deliver(@a, @c)
    assert_equal [ false, 0 ], N.catch_up!(@c.sql, started_at: started, high: 3, low: 1)
    assert_equal 'active', status(@c)
  end

  test 'between the two marks the state stays as it was: no flapping' do
    started = Time.now - 1
    write(@a, 3)
    reach(@c, @a)
    reach(@c, @b)
    assert_equal [ false, 3 ], N.catch_up!(@c.sql, started_at: started, high: 5, low: 1), 'not catching up: stays so'
    write(@a, 4)
    reach(@c, @a)
    assert_equal [ true, 7 ], N.catch_up!(@c.sql, started_at: started, high: 5, low: 1)
    H.deliver(@a, @c)
    write(@a, 3)
    reach(@c, @a)
    assert_equal [ true, 3 ], N.catch_up!(@c.sql, started_at: started, high: 5, low: 1), 'catching up: stays so above the low mark'
  end

  test 'starting, it is catching up until it has heard from every peer (a minute at most); a peer out of reach does not count' do
    started = Time.now
    write(@a, 5)
    assert_equal [ true, nil ], N.catch_up!(@c.sql, started_at: started, first: true, high: 3, low: 1), 'no peer reached yet'
    assert_equal 'catching_up', status(@c)
    reach(@c, @b) # (b has none of a's five either)
    assert_equal [ true, nil ], N.catch_up!(@c.sql, started_at: started, high: 3, low: 1), 'a still to hear from'
    # a minute on, a never reached: judged by b, which holds nothing c lacks
    assert_equal [ false, 0 ], N.catch_up!(@c.sql, started_at: started, high: 3, low: 1, now: started + 61)
    # a reached before the replicator started (an old contact): not counted
    reach(@c, @a)
    assert_equal 5, N.lag(@c.sql, since: started)[2]
    assert_equal 0, N.lag(@c.sql, since: Time.now + 1)[2]
  end

  # A split healed: each side lacks what the other wrote. Both stepping aside
  # would leave no node to serve (with two nodes, or all three after a split
  # of one from two): only a side far behind a peer that holds nearly all it
  # holds steps aside.
  test 'a split healed: two sides that both wrote both serve; a side that wrote far less is catching up' do
    started = Time.now - 1
    write(@a, 8)
    write(@c, 6)
    [ [ @a, @c ], [ @c, @a ], [ @a, @b ], [ @c, @b ] ].each { |from, to| reach(from, to) }
    assert_equal [ false, 0 ], N.catch_up!(@a.sql, started_at: started, high: 3, low: 1), 'a lacks c\'s six, c lacks a\'s eight'
    assert_equal [ false, 0 ], N.catch_up!(@c.sql, started_at: started, high: 3, low: 1)
    assert_equal 'active', status(@a)
    assert_equal 'active', status(@c)
    write(@a, 60) # (a's side wrote far more)
    reach(@c, @a)
    assert_equal [ true, 68 ], N.catch_up!(@c.sql, started_at: started, high: 3, low: 1), 'c lacks 68, a lacks only 6 of c\'s'
    reach(@a, @c)
    assert_equal [ false, 0 ], N.catch_up!(@a.sql, started_at: started, high: 3, low: 1)
  end

  test 'catching up for long: an alert; after half an hour health answers 200 all the same; a stopped replicator is not catching up' do
    @c.exec("UPDATE admin.vs_state SET catching_up_since = now() - interval '20 minutes', behind = 50, behind_at = now()")
    assert_equal 'catching_up', status(@c)
    assert_match(/catching up for 20 min \(50 transactions behind the others\): its health answers 503/, R::Alerts.current(@c.sql)['catching_up'])
    @c.exec("UPDATE admin.vs_state SET catching_up_since = now() - interval '31 minutes'")
    assert_equal 'active', status(@c)
    assert_match(/taking users all the same/, R::Alerts.current(@c.sql)['catching_up'])
    @c.exec("UPDATE admin.vs_state SET behind_at = now() - interval '10 minutes'")
    assert_nil N.catching_up(@c.sql)
    assert_equal 'active', status(@c)
  end
end
