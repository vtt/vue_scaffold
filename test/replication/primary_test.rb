require 'test_helper'
require_relative 'harness'

# Replication.on_primary (docs/design/replication-routing.md §6): three nodes
# voting (short timings); the app's "own database" is node b's or c's (an
# Active Record shard standing in for this node's database.yml), and blocks
# run their database work on the primary, a, while exclusive.
class PrimaryTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  SETTINGS = R::Routing::Settings.new(lease: '4s', switch_after: '5s', lock_max: '1s', failback_after: '4s', timeout: '3s')

  setup do
    @nodes = H.build(3)
    @a, @b, @c = @nodes
    @votings = @nodes.map { |node| R::Voting.new(node.conninfo, SETTINGS) }
    @threads = @votings.map { |v| Thread.new { v.run } }
    @nodes.each { |node| local_shard(node) }
    R::Primary.settings = SETTINGS
    wait_for('all on a, exclusive') { @nodes.all? { |n| n.value('SELECT vote::text || (exclusive_until > now())::text FROM admin.vs_state') == "#{@a.origin}true" } }
  end

  teardown do
    @votings&.each(&:stop)
    @threads&.each { |t| t.join(10) }
    @nodes&.each do |node|
      ActiveRecord::Base.connection_handler.remove_connection_pool('ActiveRecord::Base', role: :writing, shard: :"test_#{node.name}")
      ActiveRecord::Base.connection_handler.remove_connection_pool('ActiveRecord::Base', role: :writing, shard: :"vs_#{node.name}")
    end
    R::Primary.instance_variable_set(:@shards, nil)
    R::Primary.settings = nil
    H.teardown(@nodes)
  end

  # node's database as this process's own (ActiveRecord::Base, a shard of its own)
  def local_shard(node)
    base = ActiveRecord::Base.connection_db_config
    parts = node.conninfo.split.to_h { |kv| kv.split('=', 2) }
    config = base.configuration_hash.merge(database: parts['dbname'])
    ActiveRecord::Base.connection_handler.establish_connection(
      ActiveRecord::DatabaseConfigurations::HashConfig.new(base.env_name, "test_#{node.name}", config),
      owner_name: ActiveRecord::Base, role: :writing, shard: :"test_#{node.name}"
    )
  end

  # on node: as its app would run it
  def on(node, &) = ActiveRecord::Base.connected_to(role: :writing, shard: :"test_#{node.name}", &)

  def wait_for(what, seconds = 30)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "#{what}: not within #{seconds}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.2
    end
  end

  def parent_count(node, name) = node.value("SELECT count(*) FROM app.parents WHERE name = '#{name}'").to_i

  test "the block's database work runs on the primary, in one transaction; outside it, this node's own" do
    result = on(@b) do
      outside = ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i
      inside = R.on_primary do
        ActiveRecord::Base.connection.execute("INSERT INTO app.parents (name) VALUES ('from b')")
        [ ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i, R::Primary.inside? ]
      end
      [ outside, inside, R::Primary.inside? ]
    end
    assert_equal [ @b.origin, [ @a.origin, true ], false ], result
    assert_equal 1, parent_count(@a, 'from b')
    assert_equal 0, parent_count(@b, 'from b') # (until replicated, as any write of a's)
    assert on(@b) { R.exclusive? }

    assert_raises(RuntimeError) { on(@b) { R.on_primary { ActiveRecord::Base.connection.execute("INSERT INTO app.parents (name) VALUES ('rolled back')"); raise 'no' } } }
    assert_equal 0, parent_count(@a, 'rolled back')
  end

  test "locks taken in blocks on two nodes are one database's: the second waits for the first" do
    id = @a.value("INSERT INTO app.parents (name, n) VALUES ('counter', 0) RETURNING id")
    H.sync(@nodes)
    increment = lambda do |node|
      on(node) do
        R.on_primary(timeout: 5000) do
          conn = ActiveRecord::Base.connection
          n = conn.select_value("SELECT n FROM app.parents WHERE id = '#{id}' FOR UPDATE").to_i
          sleep 0.3 # (both read before either writes, were the lock not shared)
          conn.execute("UPDATE app.parents SET n = #{n + 1} WHERE id = '#{id}'")
        end
      end
    end
    [ Thread.new { increment.(@b) }, Thread.new { increment.(@c) } ].each(&:join)
    assert_equal '2', @a.value("SELECT n FROM app.parents WHERE id = '#{id}'")
  end

  test 'not exclusive: retried until the timeout, then NotExclusive; once exclusive again, it runs' do
    @b.exec('UPDATE admin.vs_state SET exclusive_until = NULL') # (b's view, for this moment: its replicator writes it again within a second)
    @votings[1].stop
    @threads[1].join(10)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(R::NotExclusive) { on(@b) { R.on_primary(timeout: 600) { flunk 'ran' } } }
    assert_in_delta 0.6, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, 0.5
    assert_match(/unavailable while the servers reconnect/, error.message)

    @votings[1] = R::Voting.new(@b.conninfo, SETTINGS)
    @threads[1] = Thread.new { @votings[1].run }
    assert_equal :ran, on(@b) { R.on_primary(timeout: 15_000) { :ran } } # (waits out b's start: its peers heard, a voted for)
  end

  test 'or_here: no primary within the timeout, the block runs on this node instead (its locks not reported)' do
    @b.exec('UPDATE admin.vs_state SET exclusive_until = NULL')
    @votings[1].stop
    @threads[1].join(10)
    R::Primary.watch_locks!
    id = @b.value("INSERT INTO app.parents (name) VALUES ('here') RETURNING id")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    origin = on(@b) do
      R.on_primary(timeout: 0, or_here: true) do
        ActiveRecord::Base.connection.select_value("SELECT id FROM app.parents WHERE id = '#{id}' FOR UPDATE")
        ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i
      end
    end
    assert_equal @b.origin, origin # (b's own database)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5 # (timeout 0: no wait)
    assert_raises(R::NotExclusive) { on(@b) { R.on_primary(timeout: 0) { flunk 'ran' } } } # (without it: refused as ever)
  ensure
    R::Primary.unwatch_locks!
  end

  test 'or_here with a primary: the primary as ever' do
    assert_equal @a.origin, on(@b) { R.on_primary(or_here: true) { ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i } }
  end

  test 'locally: a row lock meant for this node alone, not reported; after it, reported again' do
    R::Primary.watch_locks!
    id = @b.value("INSERT INTO app.parents (name) VALUES ('mine') RETURNING id")
    lock = -> { ActiveRecord::Base.transaction { ActiveRecord::Base.connection.select_value("SELECT id FROM app.parents WHERE id = '#{id}' FOR UPDATE") } }
    assert_equal id, on(@b) { R.locally { lock.call } }
    assert_raises(R::LockOutsidePrimary) { on(@b) { lock.call } }
  ensure
    R::Primary.unwatch_locks!
  end

  test 'a block over lock_max is rolled back' do
    error = assert_raises(StandardError) do
      on(@b) do
        R.on_primary do
          ActiveRecord::Base.connection.execute("INSERT INTO app.parents (name) VALUES ('too slow')")
          sleep 1.3
          ActiveRecord::Base.connection.execute('SELECT 1') # (ended by transaction_timeout; on PostgreSQL 16 by the check before commit)
        end
      end
    end
    assert_kind_of StandardError, error
    assert_equal 0, parent_count(@a, 'too slow')
    assert_equal :again, on(@b) { R.on_primary { :again } } # (the shard's pool recovers from the terminated connection)
  end

  test 'on the primary itself, the block runs on its own database; inside an open transaction: refused' do
    assert_equal @a.origin, on(@a) { R.on_primary { ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i } }
    error = assert_raises(ArgumentError) { on(@b) { ActiveRecord::Base.transaction { R.on_primary { 1 } } } }
    assert_match(/inside a transaction already open/, error.message)
  end

  test 'nested blocks are the outer one' do
    assert_equal @a.origin, on(@c) { R.on_primary { R.on_primary { ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i } } }
  end

  test 'a row lock outside on_primary in a cluster: raised here (test), not inside a block, not the queue polling' do
    R::Primary.watch_locks!
    id = @b.value("INSERT INTO app.parents (name) VALUES ('locked') RETURNING id")
    error = assert_raises(R::LockOutsidePrimary) do
      on(@b) { ActiveRecord::Base.transaction { ActiveRecord::Base.connection.select_value("SELECT id FROM app.parents WHERE id = '#{id}' FOR UPDATE") } }
    end
    assert_match(/on_primary/, error.message)
    on(@b) { ActiveRecord::Base.transaction { ActiveRecord::Base.connection.select_value('SELECT id FROM app.parents FOR UPDATE SKIP LOCKED LIMIT 1') } }
    H.sync(@nodes)
    assert_equal id, on(@b) { R.on_primary { ActiveRecord::Base.connection.select_value("SELECT id FROM app.parents WHERE id = '#{id}' FOR UPDATE") } }
  ensure
    R::Primary.unwatch_locks!
  end

  # the primary's database refusing this node's app role, as a pg_hba.conf
  # without a line for it does (production: Rails' NoDatabaseError, "Database
  # not found"): its shard pointed at a database that isn't there, which Rails
  # names the same way
  def refusing
    original = R::Primary.method(:shard_for)
    R::Primary.instance_variable_set(:@shards, nil)
    R::Primary.define_singleton_method(:shard_for) { |node, conninfo| original.call(node, conninfo.sub(/dbname=\S+/, 'dbname=vs_no_such_database')) }
    R::Primary.forget_probe!
    yield
  ensure
    R::Primary.define_singleton_method(:shard_for, original) if original
    R::Primary.instance_variable_set(:@shards, nil)
    R::Primary.forget_probe!
  end

  test "the primary's database refusing this node: or_here runs here at once; without it, NotExclusive after the timeout" do
    refusing do
      here = on(@b) { R.on_primary(timeout: 0, or_here: true) { ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i } }
      assert_equal @b.origin, here
      assert_raises(R::NotExclusive) { on(@b) { R.on_primary(timeout: 300) { flunk 'never run' } } }
    end
    assert_equal @a.origin, on(@b) { R.on_primary { ActiveRecord::Base.connection.select_value('SELECT origin FROM admin.vs_state').to_i } }, 'reached again'
  end

  test "unreachable_primary and the alert primary_refused: PostgreSQL's words, on a node not the primary only" do
    R::Primary.forget_probe!
    assert_nil on(@b) { R::Primary.unreachable_primary }, 'reached'
    refusing do
      node, error = on(@b) { R::Primary.unreachable_primary }
      assert_equal @a.name, node
      assert_match(/vs_no_such_database/, error)
      assert_no_match(/Database not found/, error)
      alerts = {}
      on(@b) { R::Alerts.primary_alert(alerts) }
      assert_match(/can't open #{@a.name}'s database.*pg_hba\.conf/, alerts["primary_refused:#{@a.name}"])
      assert_includes R::Alerts::CRITICAL, 'primary_refused'
      assert_includes R::Alerts::NODE_OWN, 'primary_refused'
      R::Primary.forget_probe!
      assert_nil on(@a) { R::Primary.unreachable_primary }, 'the primary itself: nothing to open'
    end
  end

  test 'cut off from the primary partway: PrimaryLost, never run again' do
    runs = 0
    assert_raises(R::PrimaryLost) do
      on(@b) do
        R.on_primary do
          runs += 1
          conn = ActiveRecord::Base.connection
          conn.execute('SELECT pg_terminate_backend(pg_backend_pid())') rescue nil # (the primary's server drops this session)
          conn.execute('SELECT 1')
        end
      end
    end
    assert_equal 1, runs
  end
end
