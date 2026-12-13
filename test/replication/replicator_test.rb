require 'test_helper'
require_relative 'harness'

# The peer role (§7.1, §16) and the replicator process (§7.2): nodes connected
# as vs_peer, delivery woken by commits.
class ReplicatorTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  PASSWORD = 'vs-peer-test-password-0123456789abcdef'.freeze

  setup do
    @nodes = H.build(3)
    # (vs_peer is the server's role, shared with every database there, a dev
    # node's too: its password, as stored, is put back after each test)
    @saved_password = H.admin.select_value("SELECT rolpassword FROM pg_authid WHERE rolname = 'vs_peer'") rescue nil
    VueScaffold::Replication::Schema.create_role!(H.admin, password: PASSWORD)
    @nodes.each { |node| VueScaffold::Replication::Schema.install!(node.sql) } # grants on each database
    @peer_info = ->(node) { H.server.merge(host: H.server[:host] || 'localhost', user: 'vs_peer', password: PASSWORD, dbname: node.db).map { |k, v| "#{k}=#{v}" }.join(' ') }
    begin
      VueScaffold::Replication::Sql.connect(@peer_info[@nodes.first]).close
    rescue PG::Error => e
      skip "can't log in as vs_peer over TCP here (pg_hba.conf?): #{e.message.lines.first}"
    end
    @nodes.each do |node|
      @nodes.each { |other| VueScaffold::Replication::Node.add_peer!(node.sql, origin: other.origin, node: other.name, conninfo: @peer_info[other]) }
    end
  end

  teardown do
    H.teardown(@nodes)
    H.admin.execute("ALTER ROLE vs_peer PASSWORD #{H.admin.quote(@saved_password)}") if @saved_password # (a stored SCRAM verifier: kept as is)
  end

  test 'a peer can call the replication functions and nothing else' do
    peer = VueScaffold::Replication::Sql.connect(@peer_info[@nodes.first])
    epoch = @nodes.first.value('SELECT epoch FROM admin.vs_state')
    hello = JSON.parse(peer.exec_params('SELECT admin.vs_hello($1::uuid, 2::smallint, NULL)', [ epoch ]).getvalue(0, 0))
    assert_equal 'active', hello['status']
    [
      'SELECT * FROM app.parents',
      'SELECT * FROM admin.vs_state',
      'INSERT INTO app.parents (name) VALUES (\'x\')',
      "SELECT admin.vs_apply_change('app.parents', 1::smallint, gen_random_uuid(), 'D', 1, 1, '{}')",
      "SELECT admin.vs_delete_row('app.parents', gen_random_uuid())"
    ].each do |sql|
      assert_raises(PG::InsufficientPrivilege, sql) { peer.execute(sql) }
    end
  ensure
    peer&.close
  end

  test 'the replicator delivers a commit to every peer within moments' do
    replicators = @nodes.map { |node| VueScaffold::Replication::Replicator.new(node.conninfo, poll: 1) }
    threads = replicators.map { |r| Thread.new { r.run } }
    sleep 0.5 # connected
    id = @nodes[0].value("INSERT INTO app.parents (name) VALUES ('Apollo') RETURNING id")
    @nodes[2].exec("UPDATE app.parents SET n = 1 WHERE id = '#{id}'") rescue nil # may not be there yet: then nothing
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    until @nodes.all? { |node| node.value("SELECT name FROM app.parents WHERE id = '#{id}'") == 'Apollo' }
      flunk "not delivered within 5 s: #{replicators.flat_map { |r| Array.new(r.errors.size) { r.errors.pop.message } }.uniq.inspect}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > 5
      sleep 0.01
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 2, "delivered in #{elapsed.round(3)} s"
    errors = replicators.flat_map { |r| Array.new(r.errors.size) { r.errors.pop } }
    assert_empty errors.map(&:message)
    # each peer's last contact recorded (the status page, the alerts)
    assert_equal 2, @nodes[0].value('SELECT count(*) FROM admin.vs_peer_status WHERE contacted_at IS NOT NULL AND error IS NULL').to_i
  ensure
    replicators&.each(&:stop)
    threads&.each { |t| t.join(5) }
  end

  test 'after its database restarts, commits still wake the replicator at once (not only the poll)' do
    replicators = @nodes.map { |node| VueScaffold::Replication::Replicator.new(node.conninfo, poll: 30) }
    threads = replicators.map { |r| Thread.new { r.run } }
    sleep 0.5
    H.admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{@nodes[0].db}' AND pid <> pg_backend_pid()")
    @nodes[0].sql = VueScaffold::Replication::Sql.connect(@nodes[0].conninfo) # (ours went too)
    sleep 3 # listening again (LISTEN_RETRY, 2 s)
    id = @nodes[0].value("INSERT INTO app.parents (name) VALUES ('after the restart') RETURNING id")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    until @nodes.all? { |node| node.value("SELECT name FROM app.parents WHERE id = '#{id}'") }
      flunk 'not delivered within 10 s: woken only by the poll (30 s)?' if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > 10
      sleep 0.05
    end
    assert_empty replicators.flat_map { |r| Array.new(r.errors.size) { r.errors.pop } }.grep_v(PG::ConnectionBad).map(&:message)
  ensure
    replicators&.each(&:stop)
    threads&.each { |t| t.join(5) }
  end

  # (found by the soak test: the node's server down at a tick, the connect
  # raised out of the main loop and the replicator exited; nothing it should
  # have delivered went until it was started again)
  test 'its own database refusing connections for a while, the replicator waits, then goes on' do
    log = StringIO.new
    local = @nodes[0].conninfo
    down = true
    stub = Module.new do
      define_method(:connect) do |info|
        raise PG::ConnectionBad, 'connection refused (the server down)' if down && info == local
        super(info)
      end
    end
    VueScaffold::Replication::Sql.singleton_class.prepend(stub)
    replicator = VueScaffold::Replication::Replicator.new(local, poll: 1, logger: Logger.new(log))
    thread = Thread.new { replicator.run }
    sleep 2.5 # (ticks with the server down)
    assert thread.alive?, "the replicator exited: #{log.string.lines.last}"
    down = false
    id = @nodes[0].value("INSERT INTO app.parents (name) VALUES ('after the server came back') RETURNING id")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    until @nodes.all? { |node| node.value("SELECT name FROM app.parents WHERE id = '#{id}'") }
      flunk "not delivered within 10 s: #{log.string.lines.last(3).join}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > 10
      sleep 0.1
    end
    assert_match(/local database: connection refused/, log.string)
  ensure
    down = false
    replicator&.stop
    thread&.join(5)
  end

  test 'a bug raising in the main loop or the listener is logged, and the replicator goes on' do
    log = StringIO.new
    broken = true
    stub = Module.new do
      define_method(:cut_off?) { |*args| broken ? raise(NoMethodError, 'a bug in the clock log') : super(*args) }
    end
    VueScaffold::Replication::Clock.singleton_class.prepend(stub)
    replicator = VueScaffold::Replication::Replicator.new(@nodes[0].conninfo, poll: 1, logger: Logger.new(log))
    def replicator.wake_all = raise(ArgumentError, 'a bug in the listener') # (raised each time it listens again)
    thread = Thread.new { replicator.run }
    sleep 3
    assert thread.alive?, "the replicator exited: #{log.string.lines.last}"
    assert_match(/local database: NoMethodError: a bug in the clock log/, log.string)
    assert_match(/listening \(again in 2s\): ArgumentError: a bug in the listener/, log.string)
    assert_equal 1, log.string.scan(/a bug in the clock log\n.*replicator_test\.rb/).size, 'its backtrace logged once while it repeats'
    broken = false
    replicator.singleton_class.remove_method(:wake_all)
    id = @nodes[0].value("INSERT INTO app.parents (name) VALUES ('after the bugs') RETURNING id")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    until @nodes.all? { |node| node.value("SELECT name FROM app.parents WHERE id = '#{id}'") }
      flunk "not delivered within 10 s: #{log.string.lines.last(3).join}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > 10
      sleep 0.1
    end
  ensure
    broken = false
    replicator&.stop
    thread&.join(5)
  end

  test 'a running replicator drops a removed peer and picks membership up by itself' do
    log = StringIO.new
    replicator = VueScaffold::Replication::Replicator.new(@nodes[0].conninfo, poll: 1, logger: Logger.new(log))
    thread = Thread.new { replicator.run }
    sleep 1.5
    assert_match(/connected to b/, log.string)
    VueScaffold::Replication::Node.remove!(@nodes[0].sql, 'c')
    sleep 2
    assert_match(/c left/, log.string)
  ensure
    replicator&.stop
    thread&.join(5)
  end

  test 'the replicator measures each peer\'s clock, and records clocks apart on reconnecting after a split (§5.3, §5.4)' do
    a, b, = @nodes
    H.admin.execute("ALTER DATABASE #{b.db} SET vs.clock_offset_ms = '5000'") # b 5 s ahead (new sessions: the peers')
    VueScaffold::Replication::Status.contact!(a.sql, b.origin)
    a.exec("UPDATE admin.vs_peer_status SET contacted_at = now() - interval '10 minutes' WHERE peer = #{b.origin}") # b silent since
    a.exec('UPDATE admin.vs_peer_status SET clock_at = NULL, clock_offset_ms = NULL') # (the harness's deliveries measured too)
    log = StringIO.new
    replicator = VueScaffold::Replication::Replicator.new(a.conninfo, poll: 1, logger: Logger.new(log))
    thread = Thread.new { replicator.run }
    deadline = Time.now + 10
    sleep 0.2 until (a.value('SELECT count(*) FROM admin.vs_peer_status WHERE clock_at IS NOT NULL').to_i == 2 && log.string.include?('connected to b')) || Time.now > deadline
    offsets = VueScaffold::Replication::Clock.offsets(a.sql)
    assert_in_delta 5_000, offsets[b.origin], 100
    assert_in_delta 0, offsets[@nodes[2].origin], 100
    assert_match(/b's clock is 5\.0 s ahead of this node's on reconnecting after 10 min/, log.string)
    assert_equal 1, a.value('SELECT count(*) FROM admin.vs_clock_events').to_i
    assert_match(/time service/, a.value('SELECT service FROM admin.vs_clock_events')) # (logged meanwhile, or no record: timing)
    assert_match(/clock_split:b/, VueScaffold::Replication::Alerts.current(a.sql).keys.join(' '))
  ensure
    replicator&.stop
    thread&.join(5)
  end

  test 'the health report: active, and what each peer lacks' do
    a = @nodes[0]
    a.exec("INSERT INTO app.parents (name) VALUES ('x')")
    report = VueScaffold::Replication::Health.report(a.sql)
    assert_equal 'active', report[:status]
    assert_equal %w[b c], report[:peers].map { |p| p[:node] }
    assert(report[:peers].all? { |p| p[:pending] >= 1 })
    a.exec('UPDATE admin.vs_state SET system_identifier = 1')
    VueScaffold::Replication::Node.check!(a.sql)
    assert_equal 'stopped', VueScaffold::Replication::Health.report(a.sql)[:status]
  end
end
