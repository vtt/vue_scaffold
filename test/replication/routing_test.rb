require 'test_helper'

# The primary for on_primary blocks (docs/design/replication-routing.md): the settings
# (§3.1), the election (§3.2) and exclusivity (§5), on a made-up monotonic
# clock; no servers.
class RoutingTest < ActiveSupport::TestCase
  R = VueScaffold::Replication::Routing
  Obs = R::Observation

  def settings(**options) = R::Settings.new({ lease: '10s', switch_after: '15s', lock_max: '5s', failback_after: '5m' }.merge(options))

  # peers' observations: {origin => vote}, all answered at `at`, fit, same settings
  def seen(votes, at:, eligible: true, same: true)
    votes.to_h { |origin, vote| [ origin, Obs.new(vote: vote, eligible: eligible, same_settings: same, sent_at: at, answered_at: at) ] }
  end

  def step(election, now:, peers:, vote:, members: [ 1, 2, 3 ], order: [ 1, 2, 3 ], own_eligible: true, own_active: true, witnesses: [])
    election.step(now: now, members: members, order: order, peers: peers, own_eligible: own_eligible, own_active: own_active, vote: vote, witnesses: witnesses)
  end

  test 'settings: defaults, checks; the digest covers what every node must share' do
    defaults = R::Settings.new(nil)
    assert_equal [ [], 10.0, 15.0, 5.0, 300.0, 3.0 ], [ defaults.priority, defaults.lease, defaults.switch_after, defaults.lock_max, defaults.failback_after, defaults.timeout ]
    assert_equal 'raise', defaults.locks_outside_rule # (test)
    s = settings(priority: %w[fsn hel])
    assert_match(/\Av1:\h{16}\z/, s.digest)
    assert_equal s.digest, settings(priority: %w[fsn hel], timeout: '10s', locks_outside: 'log').digest # (each node's own)
    assert_not_equal s.digest, settings(priority: %w[hel fsn]).digest
    assert_not_equal s.digest, settings(priority: %w[fsn hel], lease: '9s').digest
    assert_equal false, settings(failback_after: false).failback_after
    assert_equal 0.25, settings(timeout: '250ms').timeout
    error = assert_raises(ArgumentError) { settings(switch_after: '14s') }
    assert_match(/switch_after \(14.0s\) must be at least lease \+ lock_max \(15.0s\)/, error.message)
    [ { mode: 'primary' }, { locks_outside: 'warn' }, { lease: '3s', switch_after: '20s' }, { priority: %w[a a] }, { lease: 'soon' }, { primery: 'x' } ].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { settings(**bad) }
    end
  end

  test 'starting: no vote until every peer answered (or a minute); then the first in priority, exclusive with a majority' do
    e = R::Election.new(settings, me: 2, started_at: 0)
    result = step(e, now: 1, peers: seen({ 1 => nil }, at: 1), vote: nil)
    assert_nil result.wanted # (3 not heard from yet)
    result = step(e, now: 2, peers: seen({ 1 => nil, 3 => nil }, at: 2), vote: nil)
    assert_equal 1, result.wanted
    assert_nil result.exclusive_until # (no vote held yet)
    # voting for 1, and 1 and 3 back it, read at 3 and 4: until the second-latest lapses, capped by 1's own
    peers = seen({ 1 => 1 }, at: 3).merge(seen({ 3 => 1 }, at: 4))
    result = step(e, now: 4.5, peers: peers, vote: 1)
    assert_equal 1, result.wanted
    assert_equal 13, result.exclusive_until # (1's answer at 3 + lease: itself and 1 make two of three)
    assert_not result.disagree

    alone = R::Election.new(settings, me: 2, started_at: 0)
    assert_equal 2, step(alone, now: 61, peers: {}, vote: nil).wanted # (nobody answered for a minute: itself, serving its side)
  end

  test 'a replicator restarted with a vote: keeps it while it waits for its peers, exclusive again as soon as they back it' do
    e = R::Election.new(settings, me: 2, started_at: 0)
    result = step(e, now: 1, peers: seen({ 1 => 1 }, at: 1), vote: 1) # (3 down: not every peer heard from)
    assert_equal 1, result.wanted, 'kept, not withdrawn'
    assert_equal 11, result.exclusive_until, 'itself and 1: two of three'
    assert_nil step(R::Election.new(settings, me: 2, started_at: 0), now: 1, peers: seen({ 1 => 1 }, at: 1), vote: nil).wanted, 'without one: none until ready, as ever'
  end

  test 'one node: always exclusive' do
    e = R::Election.new(settings, me: 1, started_at: 0)
    result = step(e, now: 0, peers: {}, vote: 1, members: [ 1 ], order: [ 1 ])
    assert_equal 1, result.wanted
    assert_equal Float::INFINITY, result.exclusive_until
  end

  test 'a strict majority: 2 of 3 holds, a tie (2 of 4) does not; votes for others and lapsed votes do not count' do
    e = R::Election.new(settings, me: 1, started_at: 0)
    assert_equal 10, step(e, now: 1, peers: seen({ 2 => 1, 3 => 2 }, at: 0), vote: 1).exclusive_until
    assert step(e, now: 1, peers: seen({ 2 => 1, 3 => 2 }, at: 0), vote: 1).disagree
    assert_nil step(e, now: 11, peers: seen({ 2 => 1, 3 => 1 }, at: 0), vote: 1).exclusive_until # (both read at 0: lapsed at 10)
    four = { members: [ 1, 2, 3, 4 ], order: [ 1, 2, 3, 4 ] }
    assert_nil step(e, now: 1, peers: seen({ 2 => 1, 3 => 2, 4 => 2 }, at: 0), vote: 1, **four).exclusive_until
    assert_equal 10, step(e, now: 1, peers: seen({ 2 => 1, 3 => 1, 4 => 2 }, at: 0), vote: 1, **four).exclusive_until
    assert_nil step(e, now: 1, peers: seen({ 2 => 1, 3 => 1 }, at: 0, same: false), vote: 1).exclusive_until # (settings apart: not counted)
  end

  test 'the primary out of reach: kept for switch_after, then the next in priority; not exclusive meanwhile' do
    e = R::Election.new(settings, me: 2, started_at: 0)
    assert_equal 1, step(e, now: 0, peers: seen({ 1 => 1, 3 => 1 }, at: 0), vote: 1).wanted
    # 1 stops answering after 0; 3 still answers
    result = step(e, now: 10, peers: seen({ 1 => 1 }, at: 0).merge(seen({ 3 => 1 }, at: 10)), vote: 1)
    assert_equal 1, result.wanted # (unreached since 10 > 0 + reach window: 0 s unfit so far)
    assert_nil result.exclusive_until # (its own answer lapsed at 10)
    assert_equal 1, step(e, now: 24, peers: seen({ 1 => 1 }, at: 0).merge(seen({ 3 => 1 }, at: 24)), vote: 1).wanted
    assert_equal 2, step(e, now: 25, peers: seen({ 1 => 1 }, at: 0).merge(seen({ 3 => 1 }, at: 25)), vote: 1).wanted # (15 s unfit)
  end

  test 'back and fit for failback_after: back to it, earlier not; failback_after false: never' do
    e = R::Election.new(settings, me: 3, started_at: 0)
    step(e, now: 0, peers: seen({ 2 => 2 }, at: 0), vote: 2) # (1 not answering: unfit)
    assert_equal 2, step(e, now: 100, peers: seen({ 1 => 1, 2 => 2 }, at: 100), vote: 2).wanted
    assert_equal 2, step(e, now: 399, peers: seen({ 1 => 1, 2 => 2 }, at: 399), vote: 2).wanted
    assert_equal 1, step(e, now: 400, peers: seen({ 1 => 1, 2 => 2 }, at: 400), vote: 2).wanted

    never = R::Election.new(settings(failback_after: false), me: 3, started_at: 0)
    step(never, now: 0, peers: seen({ 2 => 2 }, at: 0), vote: 2)
    assert_equal 2, step(never, now: 1000, peers: seen({ 1 => 1, 2 => 2 }, at: 1000), vote: 2).wanted
  end

  test 'a node catching up is passed over; settings apart or this node stopped: no vote' do
    e = R::Election.new(settings, me: 3, started_at: 0)
    peers = { 1 => Obs.new(vote: nil, eligible: false, same_settings: true, sent_at: 0, answered_at: 0) }.merge(seen({ 2 => nil }, at: 0))
    assert_equal 2, step(e, now: 0, peers: peers, vote: nil).wanted
    assert_equal 1, step(e, now: 0, peers: seen({ 1 => nil, 2 => nil }, at: 0), vote: nil, own_eligible: false).wanted
    result = step(e, now: 0, peers: seen({ 1 => nil }, at: 0).merge(seen({ 2 => nil }, at: 0, same: false)), vote: 1)
    assert_nil result.wanted
    assert_equal [ 2 ], result.settings_differ
    assert_nil step(e, now: 0, peers: seen({ 1 => 1, 2 => 1 }, at: 0), vote: 1, own_active: false).wanted
  end

  # reached, active, catching up (design §15)
  def catching(votes, at:)
    votes.to_h { |origin, vote| [ origin, Obs.new(vote: vote, eligible: false, catching: true, same_settings: true, sent_at: at, answered_at: at) ] }
  end

  test 'every replicator restarted at once, all catching up: the vote for the primary kept, not each node for itself' do
    # node 2 still votes for 1 (vs_state outlives the restart); 1 and 3 answer, catching up, as does this node
    e = R::Election.new(settings, me: 2, started_at: 0)
    [ 0, 20, 59, 90 ].each do |now|
      assert_equal 1, step(e, now: now, peers: catching({ 1 => 1, 3 => 1 }, at: now), vote: 1, own_eligible: false).wanted, "at #{now}: nobody fit, 1 reached: kept"
    end
    # 3, cut off in the same way, catching up too: the same
    three = R::Election.new(settings, me: 3, started_at: 0)
    assert_equal 1, step(three, now: 30, peers: catching({ 1 => 1, 2 => 1 }, at: 30), vote: 1, own_eligible: false).wanted
  end

  test 'starting with every node catching up (a cluster starting, a deploy): the first in priority reached, the same for all, not each itself' do
    [ 1, 2, 3 ].each do |me|
      e = R::Election.new(settings, me: me, started_at: 0)
      others = [ 1, 2, 3 ] - [ me ]
      assert_equal 1, step(e, now: 1, peers: catching(others.to_h { |o| [ o, nil ] }, at: 1), vote: nil, own_eligible: false).wanted, "node #{me}"
    end
    # 1 out of reach, 2 and 3 catching up: 2, for both
    assert_equal 2, step(R::Election.new(settings, me: 3, started_at: 0), now: 61, peers: catching({ 2 => nil }, at: 61), vote: nil, own_eligible: false).wanted
    # one fit: it, before any catching up
    e = R::Election.new(settings, me: 3, started_at: 0)
    assert_equal 2, step(e, now: 1, peers: catching({ 1 => nil }, at: 1).merge(seen({ 2 => nil }, at: 1)), vote: nil, own_eligible: false).wanted
  end

  test 'votes split (each on its own), no majority behind any: the candidate after switch_after, not at failback' do
    [ 2, 3 ].each do |me|
      e = R::Election.new(settings, me: me, started_at: 0)
      votes = ->(at) { seen(([ 1, 2, 3 ] - [ me ]).to_h { |o| [ o, o ] }, at: at) } # (each peer votes for itself)
      assert_equal me, step(e, now: 0, peers: votes.call(0), vote: me).wanted
      assert_equal me, step(e, now: 14, peers: votes.call(14), vote: me).wanted
      assert_equal 1, step(e, now: 15, peers: votes.call(15), vote: me).wanted, "node #{me}: unbacked for switch_after"
    end
    # back from a split's minority side, on its own vote while 1 and 2 back 1: joins them
    e = R::Election.new(settings, me: 3, started_at: 0)
    step(e, now: 0, peers: seen({ 1 => 1, 2 => 1 }, at: 0), vote: 3)
    assert_equal 1, step(e, now: 15, peers: seen({ 1 => 1, 2 => 1 }, at: 15), vote: 3).wanted
    # backed by a majority: kept (until failback), however long
    kept = R::Election.new(settings, me: 3, started_at: 0)
    step(kept, now: 0, peers: seen({ 1 => 1, 2 => 2 }, at: 0), vote: 2)
    assert_equal 2, step(kept, now: 100, peers: seen({ 1 => 1, 2 => 2 }, at: 100), vote: 2).wanted
  end

  test 'the first in priority back (a reboot, maintenance, a split\'s minority side) on its own vote while the others back 2: joins 2 after switch_after, back to itself at failback' do
    e = R::Election.new(settings, me: 1, started_at: 0)
    others = ->(at, votes = { 2 => 2, 3 => 2 }) { seen(votes, at: at) }
    assert_equal 1, step(e, now: 0, peers: others.call(0), vote: 1).wanted # (fit, first in priority: its own candidate)
    assert_equal 1, step(e, now: 14, peers: others.call(14), vote: 1).wanted
    result = step(e, now: 15, peers: others.call(15), vote: 1)
    assert_equal 2, result.wanted, 'the majority\'s primary, not its own candidate until failback'
    assert_nil result.exclusive_until
    assert step(e, now: 16, peers: others.call(16), vote: 2).exclusive_until
    assert_equal 2, step(e, now: 299, peers: others.call(299), vote: 2).wanted
    assert_equal 1, step(e, now: 300, peers: others.call(300), vote: 2).wanted # (fit since 0: failback)
  end

  test 'a failback moving one node at a time: a node just moved keeps its new vote while the others follow' do
    e = R::Election.new(settings, me: 2, started_at: 0)
    step(e, now: 0, peers: seen({ 1 => 2, 3 => 2 }, at: 0), vote: 2)
    assert_equal 1, step(e, now: 300, peers: seen({ 1 => 2, 3 => 2 }, at: 300), vote: 2).wanted # (failback)
    assert_equal 1, step(e, now: 301, peers: seen({ 1 => 2, 3 => 2 }, at: 301), vote: 1).wanted, 'the others not yet moved: not back to 2'
    assert step(e, now: 303, peers: seen({ 1 => 1, 3 => 1 }, at: 303), vote: 1).exclusive_until
  end

  test 'votes of the others apart, or lapsed, or for a node out of reach: no majority to join, the candidate' do
    e = R::Election.new(settings, me: 3, started_at: 0)
    step(e, now: 0, peers: seen({ 1 => 1, 2 => 2 }, at: 0), vote: 3)
    assert_equal 1, step(e, now: 15, peers: seen({ 1 => 1, 2 => 2 }, at: 15), vote: 3).wanted # (apart: the candidate)
    lapsed = R::Election.new(settings, me: 1, started_at: 0)
    step(lapsed, now: 0, peers: seen({ 2 => 2, 3 => 2 }, at: 0), vote: 1)
    assert_equal 1, step(lapsed, now: 15, peers: seen({ 2 => 2 }, at: 15).merge(seen({ 3 => 2 }, at: 0)), vote: 1).wanted # (3's vote older than the lease)
  end

  test 'the primary reached but catching up: kept for CATCHING_GRACE (not switch_after), then a fit candidate' do
    e = R::Election.new(settings, me: 2, started_at: 0)
    peers = ->(at) { catching({ 1 => 1 }, at: at).merge(seen({ 3 => 1 }, at: at)) }
    assert_equal 1, step(e, now: 0, peers: peers.call(0), vote: 1).wanted
    assert_equal 1, step(e, now: 30, peers: peers.call(30), vote: 1).wanted # (past switch_after: a restart's catching up)
    assert_equal 1, step(e, now: 59, peers: peers.call(59), vote: 1).wanted
    assert_equal 2, step(e, now: 60, peers: peers.call(60), vote: 1).wanted # (this node fit, first after 1)
  end

  test 'the primary out of reach with no node fit: this node after switch_after, as ever (cut off, it serves its side)' do
    e = R::Election.new(settings, me: 2, started_at: 0)
    step(e, now: 0, peers: catching({ 1 => 1, 3 => 1 }, at: 0), vote: 1, own_eligible: false)
    assert_equal 1, step(e, now: 14, peers: catching({ 3 => 1 }, at: 14), vote: 1, own_eligible: false).wanted
    assert_equal 2, step(e, now: 20, peers: catching({ 3 => 1 }, at: 20), vote: 1, own_eligible: false).wanted
  end

  test 'priority from settings; members not listed come after, by origin' do
    e = R::Election.new(settings, me: 1, started_at: 0)
    assert_equal 3, step(e, now: 0, peers: seen({ 2 => nil, 3 => nil }, at: 0), vote: nil, order: [ 3, 1, 2 ]).wanted
  end

  test 'witnesses count for the majority only: never a candidate, not waited for at the start' do
    e = R::Election.new(settings, me: 1, started_at: 0)
    witness = { 9 => Obs.new(vote: 1, eligible: false, same_settings: false, sent_at: 0, answered_at: 0) }
    two = { members: [ 1, 2 ], order: [ 1, 2 ], witnesses: [ 9 ] }
    assert_equal 1, step(e, now: 0, peers: seen({ 2 => 1 }, at: 0).merge(witness), vote: nil, **two).wanted
    # 2 cut off: itself and the witness, 2 of 3
    assert_equal 10, step(e, now: 1, peers: witness, vote: 1, **two).exclusive_until
    # the witness backing another: a tie of one each, not a majority
    other = { 9 => Obs.new(vote: 2, eligible: false, same_settings: false, sent_at: 0, answered_at: 0) }
    assert_nil step(e, now: 1, peers: other, vote: 1, **two).exclusive_until
    assert_not step(e, now: 1, peers: seen({ 2 => 1 }, at: 0).merge(other), vote: 1, **two).disagree # (the witness's vote isn't a disagreement)
  end
end
