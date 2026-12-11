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

  teardown { H.teardown(@nodes) }

  test 'a peer can call the replication functions and nothing else' do
    peer = VueScaffold::Replication::Sql.connect(@peer_info[@nodes.first])
    epoch = @nodes.first.value('SELECT epoch FROM admin.vs_state')
    hello = JSON.parse(peer.exec_params('SELECT admin.vs_hello($1::uuid, 2::smallint)', [ epoch ]).getvalue(0, 0))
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
    replicators = @nodes.map { |node| VueScaffold::Replication::Replicator.new(node.conninfo) }
    threads = replicators.map { |r| Thread.new { r.run } }
    sleep 0.5 # connected
    id = @nodes[0].value("INSERT INTO app.parents (name) VALUES ('Apollo') RETURNING id")
    @nodes[2].exec("UPDATE app.parents SET n = 1 WHERE id = '#{id}'") rescue nil # may not be there yet: then nothing
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    until @nodes.all? { |node| node.value("SELECT name FROM app.parents WHERE id = '#{id}'") == 'Apollo' }
      flunk 'not delivered within 5 s' if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > 5
      sleep 0.01
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 2, "delivered in #{elapsed.round(3)} s"
    errors = replicators.flat_map { |r| Array.new(r.errors.size) { r.errors.pop } }
    assert_empty errors.map(&:message)
  ensure
    replicators&.each(&:stop)
    threads&.each { |t| t.join(5) }
  end
end
