require 'test_helper'
require_relative 'harness'

# Clocks (§5.3, §5.4): peers' clocks measured on every hello and apply, the
# node that's off flagged (the others' median), splits whose clocks were apart
# recorded on reconnecting and their conflicts marked. Clocks are moved with
# vs.clock_offset_ms (test-only).
class ReplicationClockTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  Clock = R::Clock

  setup do
    @a, @b, @c = @nodes = H.build(3)
  end

  teardown do
    H.teardown(@nodes)
  end

  # node's clock moved by ms: its own session and every new one (peers')
  def skew(node, ms)
    H.admin.execute("ALTER DATABASE #{node.db} SET vs.clock_offset_ms = '#{ms}'")
    node.exec("SET vs.clock_offset_ms = '#{ms}'")
  end

  # from says hello to each other node: their clocks measured
  def hello(from)
    (@nodes - [ from ]).each do |to|
      peer = R::Sql.connect(to.conninfo)
      R::Sender.new(from.sql, peer, peer_origin: to.origin).hello!
    ensure
      peer&.close
    end
  end

  test 'every hello measures the peers\' clocks; the node off from the others\' median is the one flagged' do
    skew(@b, 5_000)
    @nodes.each { |node| hello(node) }
    offsets = Clock.offsets(@a.sql)
    assert_in_delta 5_000, offsets[@b.origin], 50, "a sees b 5 s ahead"
    assert_in_delta 0, offsets[@c.origin], 50
    assert_in_delta(-5_000, Clock.offsets(@b.sql)[@a.origin], 50)
    assert_in_delta 0, Clock.own(@a.sql)[:offset], 50, 'a agrees with the median (c)'
    assert_in_delta 5_000, Clock.own(@b.sql)[:offset], 50
    assert_equal 3, Clock.own(@b.sql)[:nodes]

    assert_equal [ 'clock' ], R::Alerts.current(@b.sql).keys
    assert_match(/This node's clock is 5\.0 s ahead of the others' \(the median of 3 nodes\): concurrent writes less than 5\.0 s apart/, R::Alerts.current(@b.sql)['clock'])
    assert_empty R::Alerts.current(@a.sql)
    assert_empty R::Alerts.current(@c.sql)
  end

  test 'over a minute off: a fault; under a second: no alert; measurements go stale' do
    skew(@c, -120_000)
    @nodes.each { |node| hello(node) }
    assert_match(/clock is 2\.0 min behind the others'.*: a fault: changes are still applied/, R::Alerts.current(@c.sql)['clock_fault'])
    assert_empty R::Alerts.current(@a.sql)

    skew(@c, 300)
    @nodes.each { |node| hello(node) }
    assert_in_delta 300, Clock.own(@c.sql)[:offset], 50
    assert_empty R::Alerts.current(@c.sql), 'a warning on the status page only'

    skew(@c, -120_000)
    @nodes.each { |node| hello(node) }
    @c.exec("UPDATE admin.vs_peer_status SET clock_at = now() - interval '10 minutes'")
    assert_nil Clock.own(@c.sql), 'nothing measured lately: nothing said'
    assert_empty R::Alerts.current(@c.sql)
  end

  test 'two nodes: both flagged, since which is wrong can\'t be told' do
    skew(@b, 3_000)
    @nodes = [ @a, @b ]
    [ @a, @b ].each { |node| node.exec("UPDATE admin.vs_nodes SET state = 'gone' WHERE origin = #{@c.origin}") }
    @nodes.each { |node| hello(node) }
    assert_match(/This node's clock and b's are 3\.0 s apart \(two nodes: which is wrong can't be told\)/, R::Alerts.current(@a.sql)['clock'])
    assert_match(/This node's clock and a's are 3\.0 s apart/, R::Alerts.current(@b.sql)['clock'])
  ensure
    @nodes = [ @a, @b, @c ]
  end

  test 'reconnecting after a split with clocks apart: recorded, an alert for a day, the split\'s close conflicts marked' do
    skew(@b, 10_000)
    # a's view: b silent for 20 minutes, a's time service logged meanwhile
    R::Status.contact!(@a.sql, @b.origin)
    @a.exec("UPDATE admin.vs_peer_status SET contacted_at = now() - interval '20 minutes' WHERE peer = #{@b.origin}")
    assert Clock.cut_off?(@a.sql)
    Clock.log!(@a.sql, service: { synchronised: true, source: 'ntp.example', offset_ms: 0.2 })
    @a.exec("UPDATE admin.vs_clock_log SET at = now() - interval '10 minutes'")
    Clock.log!(@a.sql, service: { synchronised: true, source: 'ntp.example', offset_ms: 0.1 })
    assert_in_delta 0, @a.value('SELECT db_offset_ms FROM admin.vs_clock_log ORDER BY id DESC LIMIT 1').to_i, 50

    # both sides wrote the same row in the split, b first: a's later write
    # loses to b's clock, 10 s ahead (decided the wrong way); then the merge
    id = @a.value("INSERT INTO app.parents (name, n) VALUES ('Apollo', 1) RETURNING id")
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET name = 'Apollo 11', n = 3 WHERE id = '#{id}'")
    sleep 0.2
    @a.exec("UPDATE app.parents SET n = 2 WHERE id = '#{id}'")

    silent = Clock.silent_for(@a.sql, @b.origin)
    peer = R::Sql.connect(@b.conninfo)
    sender = R::Sender.new(@a.sql, peer, peer_origin: @b.origin)
    sender.hello!
    assert Clock.reconnected!(@a.sql, @b.origin, silent, sender.clock_offset)
    refute Clock.reconnected!(@a.sql, @b.origin, 5, sender.clock_offset), 'a blip is no split'
    R::Status.contact!(@a.sql, @b.origin)
    H.sync(@nodes)

    event = @a.rows('SELECT offset_ms, service, extract(epoch FROM reconnected_at - split_from) FROM admin.vs_clock_events').first
    assert_in_delta 10_000, event[0].to_i, 50
    assert_equal 'its time service synchronised throughout', event[1]
    assert_in_delta 1200, event[2].to_f, 5
    message = R::Alerts.current(@a.sql)["clock_split:b"]
    assert_match(/This node's and b's clocks were 10\.0 s apart on reconnecting .* after a split since .*: conflicts from that split between writes less than 10\.0 s apart may have been decided the wrong way \(marked on the Conflicts page\); here, its time service synchronised throughout/, message)

    conflict = @a.rows("SELECT kind, detail FROM admin.vs_conflicts WHERE record_id = '#{id}'").first
    assert_equal 'overwritten', conflict[0]
    assert JSON.parse(conflict[1])['lost_version'].to_i.positive?, "the lost write's version is recorded"
    # one more from long before the split's clocks could matter
    far = (@a.value('SELECT admin.vs_now()').to_i - (60_000 << 20))
    @a.exec("INSERT INTO admin.vs_conflicts (kind, tbl, record_id, detail) VALUES ('overwritten', 'app.parents', gen_random_uuid(), " \
            "jsonb_build_object('version', admin.vs_now(), 'lost_version', #{far}))")
    assert_equal 1, Clock.mark_conflicts!(@a.sql)
    assert_match(/Clocks 10\.0 s apart on reconnecting to b after a split .*: this may have been decided the wrong way/,
                 @a.value("SELECT clock_note FROM admin.vs_conflicts WHERE record_id = '#{id}'"))
    assert_equal 0, Clock.mark_conflicts!(@a.sql), 'marked once'

    @a.exec("UPDATE admin.vs_clock_events SET reconnected_at = now() - interval '25 hours'")
    refute R::Alerts.current(@a.sql).key?('clock_split:b'), 'after a day: off'
  ensure
    peer&.close
  end

  test 'the clock log says when the time service lost sync' do
    Clock.log!(@a.sql, service: { synchronised: true, source: 'ntp.example', offset_ms: 0.2 })
    from = @a.value("SELECT now() - interval '1 minute'")
    Clock.log!(@a.sql, service: { synchronised: false, source: nil, offset_ms: nil })
    assert_match(/its time service lost sync at \d{4}-\d\d-\d\d \d\d:\d\d UTC/, Clock.service_during(@a.sql, from))
    assert_match(/no record/, Clock.service_during(@a.sql, @a.value("SELECT now() + interval '1 minute'")))
    refute_nil Clock.time_service, 'asked of this host (whatever it has)'
  end
end
