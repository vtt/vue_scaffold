require 'test_helper'
require 'socket'
require_relative 'harness'
require_relative 'clusters'
require_relative 'fork_server'
require 'etc'

# The soak test (§17): three nodes (four at times) with real replicator processes, an app-like
# write load on each, and faults injected for as long as asked; every round,
# the faults healed, the nodes left to converge, and every pair compared (the
# consistency check, and every row and version). Not part of the suite:
#
#   SOAK=30 bin/test test/replication/soak_test.rb       # 30 minutes
#   SOAK=30 SOAK_ROUND=5 SOAK_SEED=1234 ...              # rounds of 5 minutes, a seed
#   SOAK=480 SOAK_ROUND=60 SOAK_PROFILE=extended ...     # long outages too (below)
#   VS_REP_PREFIX=vs_soak ...                            # databases of its own (beside the suite)
#   SOAK_CLUSTERS=1 ...                                  # each node on a PostgreSQL server of its own
#   SOAK_SKEW=300000 ...                                 # clocks apart: a this many ms ahead, c behind
#   SOAK_ROWS=500000 ...                                 # the parents a node holds at most (the default): above it,
#                                                        #   inserts become deletes, a large insert a large delete
#   MALLOC_ARENA_MAX=2 ...                               # long runs: glibc's malloc arenas, few (the soak's many
#                                                        #   short threads otherwise hold far more memory than they use)
#
# With SOAK_CLUSTERS, each node's database is on a server of its own (initdb
# under the soak's directory, clusters.rb): copies are pg_dump/pg_restore
# between servers (each its own system identifier, as real nodes), a
# database restart is now and then a crash (an immediate stop: WAL recovery
# at the next start), and a node down has its server stopped.
#
# Each replicator reaches each peer through a link of its own (a TCP proxy,
# one per direction) that can be cut, stalled (data held, as a network that
# stops answering) or slowed. Faults: a replicator killed (kill -9) and
# restarted, a link cut, stalled or slow, a node cut off from the others (a
# regional split), every connection to a node's database terminated, a
# schema change rolled node by node (a rolling deploy: a column of
# app.parents added, renamed, dropped or its type changed, a table created,
# renamed or dropped; the app writing each under the name it has on its node,
# old code text a type change's USING turns into a number), a 12,000-row
# transaction.
# The extended profile adds, one at a time, long ones: a node cut off for
# 15-45 minutes (both sides writing), all three cut off from each other for
# 5-20, a node down (serving no one, its replicator stopped) for 20-60 while
# the others prune, a link flapping every few seconds for minutes, one
# direction of a link cut for 10-30, a node's database lost and replaced by a
# copy of a live node's taken under load (pg_dump), the node rejoining, every
# node restarted at once and back one by one, a fourth node (d) joining from
# such a copy and staying for rounds (faults, checks and all), and later
# leaving: its writes stopped, drained (Node.drain!: every node holds all it
# wrote) and removed, its database dropped. SOAK_LONG=<n> forces one of them.
#
# Besides converged and the same everywhere, each round checks the ledger
# (every parent insert and delete acknowledged to the load holds on every
# node, but for what a lost database alone had), and that no alert is left
# (SOAK_SKEW: but a's and c's clocks', which must be there, and splits'
# whose clocks were apart); a node out of reach past the alert threshold must
# be alerted about by the others. metrics.jsonl: each node's log, held changes, database size and
# replicator memory, a line a minute.
#
# The primary (replication-routing.md): every replicator votes (priority a,
# b, c, d; SOAK_ROUTING=0: none, as before). A monitor reads every node's
# vote and exclusivity every second: two nodes exclusive at once for
# different primaries fails the soak at once (§5: what routing must never
# allow). After each heal, converged, a primary backed by a majority must be
# back within PRIMARY_BACK; at some heals (SOAK_DEPLOY, a quarter) every
# replicator is first restarted at once, as a deploy does (found in
# production: each voted for itself, no primary for 5.5 minutes).
#
# Each node also has an app process (forked as the replicators are,
# ActiveRecord on its database): it runs on_primary blocks that take the
# next number from a counter row under FOR UPDATE and insert a row with it,
# through the node's links. After each round every acknowledged row is on
# every node (but those a lost database alone had), and no number was taken
# twice under one primary (across a switch it may be: replication is
# asynchronous, the new primary may lack the old one's last writes; counted).
# And the replicators tick replicated jobs as the run task does: a cron job
# every minute, once for the cluster, each run in cron-runs.log; no slot may
# run twice, and one must run after each heal. SOAK_APP=0: neither.
# Logs, events and, on a failure, the databases (kept) under tmp/soak/.
class ReplicationSoakTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  LOCAL_COLUMNS = { 'app.parents' => %w[child_count] }.freeze
  CONVERGE = 600 # seconds for the healed nodes to converge, and
  CONVERGE_PER_TRANSACTION = 0.02 # as many more for each transaction they lacked when healed (a long split's
                                  # backlog is caught up, however slowly; one not moving still fails at 600 s)

  # A TCP proxy: one node's replicator (and claims) to another's PostgreSQL.
  class Link
    attr_reader :port, :name, :failures

    def initialize(name, target)
      @name = name
      @target = target
      @server = TCPServer.new('127.0.0.1', 0)
      @port = @server.addr[1]
      @holds = Hash.new(0)
      @mode = :up
      @pairs = []
      @lock = Mutex.new
      @failures = Queue.new # (unexpected errors: the soak fails on any, §check_threads!)
      Thread.new { accept_loop }
    end

    def mode = @lock.synchronize { @mode }

    # Faults hold a link in a mode, and overlap: it's cut while any fault
    # holds it cut, else stalled while any holds it stalled (data held), else
    # slow (each chunk delayed), else up. (One fault ending doesn't end another.)
    def hold(mode) = change { @holds[mode] += 1 }
    def release(mode) = change { @holds[mode] -= 1 if @holds[mode].positive? }
    def reset! = change { @holds.clear }

    def change
      pairs = @lock.synchronize do
        yield
        was = @mode
        @mode = %i[cut stall slow].find { |m| @holds[m].positive? } || :up
        @mode == :cut && was != :cut ? @pairs.dup : []
      end
      pairs.flatten.each { |s| s.close rescue nil }
    end

    def close
      @server.close rescue nil
      hold(:cut)
    end

    private

    # Ends only when the link is closed: one connection's failure (its
    # target refusing, a bug) is that connection's, never the link's (a
    # link whose loop ended would hang every connection for the rest of the soak)
    def accept_loop
      until @server.closed?
        client = nil
        begin
          client = @server.accept
          if mode == :cut
            client.close
            next
          end
          upstream = begin
            @target.call
          rescue SystemCallError, SocketError
            client.close
            next
          end
          pair = [ client, upstream ]
          @lock.synchronize { @pairs << pair }
          # (the sockets as arguments: the loop's variables change before a thread may start)
          Thread.new(client, upstream, pair) { |c, u, p| pump(c, u, p) }
          Thread.new(client, upstream, pair) { |c, u, p| pump(u, c, p) }
        rescue IOError, SystemCallError
          break if @server.closed?
          client&.close rescue nil # (accept itself failing: a moment, then again)
          sleep 0.1
        rescue StandardError => e
          client&.close rescue nil
          @failures << "#{@name} accepting: #{e.class}: #{e.message.lines.first&.strip} at #{e.backtrace&.first}"
        end
      end
    end

    def pump(from, to, pair)
      loop do
        data = from.readpartial(65_536)
        sleep 0.1 while mode == :stall
        break if mode == :cut
        sleep(rand(0.05..0.3)) if mode == :slow
        to.write(data)
      end
    rescue EOFError, IOError, SystemCallError
      nil
    rescue StandardError => e
      @failures << "#{@name} relaying: #{e.class}: #{e.message.lines.first&.strip} at #{e.backtrace&.first}"
    ensure
      pair.each { |s| s.close rescue nil }
      @lock.synchronize { @pairs.delete(pair) }
    end
  end

  setup do
    skip 'the soak test: SOAK=<minutes> bin/test test/replication/soak_test.rb' unless ENV['SOAK'].to_i.positive?
    @seed = (ENV['SOAK_SEED'] || Random.new_seed % 1_000_000).to_i
    @random = Random.new(@seed)
    @dir = Rails.root.join('tmp/soak', Time.now.strftime('%Y%m%d-%H%M%S')).to_s
    FileUtils.mkdir_p(@dir)
    @events = File.open(File.join(@dir, 'events.log'), 'a').tap { |f| f.sync = true }
    define_cron_job if app?
    @forks = ForkServer.new # (the replicators' parent: made while this process is still small)
    if ENV['SOAK_CLUSTERS'].present?
      skip 'SOAK_CLUSTERS: no PostgreSQL server binaries (initdb) under /usr/lib/postgresql' unless SoakClusters.available?
      @servers = %w[a b c].to_h { |name| [ name, SoakClusters.create(File.join(@dir, 'clusters'), name) ] }
      @server_lock = Mutex.new
    end
    @nodes = H.build(3, servers: @servers&.transform_values { |srv| on(srv) }, sql: app? ? APP_SQL : nil)
    @nodes.first.sql.execute("INSERT INTO app.soak_counters (id) VALUES ('#{COUNTER}')") if app?
    @socket_dir = H.admin.select_value('SHOW unix_socket_directories').split(',').first.strip unless @servers # (once: the links' threads share nothing)
    # links between every two of a, b, c and d (a fourth node that joins and
    # leaves, the extended profile: its links lead nowhere while it's out),
    # all made now so every replicator's map of them is whole from the start
    @links = {}
    NAMES.each do |from|
      NAMES.each do |to|
        next if from == to
        @links[[ NAMES.index(from) + 1, NAMES.index(to) + 1 ]] = Link.new("#{from}->#{to}", -> { pg_socket(to) })
      end
    end
    # every node knows each peer by a placeholder port, 9<its index> (an
    # origin changes when a node rejoins; the index doesn't): each
    # replicator turns it into its own link to that peer
    @nodes.each do |node|
      @nodes.each { |other| R::Node.add_peer!(node.sql, origin: other.origin, node: other.name, conninfo: peer_info(other)) }
    end
    @nodes.each { |node| skew!(node) }
    H.sync(@nodes)
    @replicators = {}
    @apps = {}
    @nodes.each { |node| start_replicator(node) }
    @counts = Hash.new(0)
    @counts_lock = Mutex.new
    # the rolling deploys (one at a time, at most one each DEPLOY_GAP), in
    # order: id => { sql:, what: } (each on every node by the end of its round)
    @migrations = {}
    @deployed = Hash.new { |h, k| h[k] = [] } # node name => the migrations its deploys ran, in order
    # what the app's code writes, as of its latest deploy: the deploys' columns
    # of app.parents and their tables, each under every name it has had (a
    # node not migrated yet has the old one); one being dropped is out at once
    # (the two-step deploy: the app stops using it first)
    @schema = { columns: {}, tables: {}, added: 0, created: 0 }
    @writable = { columns: [], tables: [] }.freeze
    @last_deploy = nil
    # node name => :down (its server off), :replacing (its database lost,
    # rejoining), :joining (d being added), :leaving (d drained, then removed),
    # :gone (d removed)
    @offline = {}
    @extra_writers = [] # (d's, when it joins mid-round)
    @deploy_lock = Mutex.new
    # the ledger: every parent a node's insert or delete was acknowledged for
    # (id => node), checked against every node after each round: what was
    # inserted and not deleted is on every node, what was deleted on none.
    # What a lost database alone had is set aside when it's lost (lost: on no
    # other node; unsure: a node holding it was out of reach to ask).
    # Ids kept packed (16 bytes, not a 36-character string): a 5-day run
    # holds millions.
    @ledger = { inserted: {}, deleted: {}, lost: Set.new, unsure: Set.new }
    @sizes = {} # node name => [ parents, children ], from the metrics (SOAK_ROWS)
    @ledger_lock = Mutex.new
    @write_locks = Hash.new { |h, k| h[k] = Mutex.new }
    @alert_misses = []
    @parent = Process.pid
    Signal.trap('USR1') { dump_threads('USR1') } # (a diagnosis: where the soak's own threads are)
    %w[TERM INT HUP].each do |signal|
      Signal.trap(signal) do
        @events.puts("#{Time.now.strftime('%H:%M:%S.%L')} signal #{signal}") rescue nil
        @replicators&.each_value { |pid| Process.kill('KILL', pid) rescue nil }
        @apps&.each_value { |pid| Process.kill('KILL', pid) rescue nil }
        exit!(1)
      end
    end
    event("seed #{@seed}; profile #{profile}; databases #{@nodes.map(&:db).join(', ')}; logs #{@dir}; MALLOC_ARENA_MAX #{ENV['MALLOC_ARENA_MAX'] || 'unset'}")
    @metrics = Thread.new { metrics_loop }
    @primary_failures = Queue.new
    @deploys = Random.new(@seed + 1) # (the deploys at heal: the faults' and the load's choices as without them)
    @terms = [] # the primary's terms as the monitor saw them: [primary, first seen, last seen] (wall clock)
    @terms_lock = Mutex.new
    @increments = { replaced: [], lost: 0, checked: 0 } # replaced: [node name, when its database was replaced]
    @primary = routing? ? Thread.new { primary_loop } : nil
  end

  teardown do
    @metrics&.kill
    @primary&.kill
    next unless @nodes
    @replicators&.each_value { |pid| Process.kill('KILL', pid) rescue nil }
    @replicators&.each_value { |pid| ForkServer.stop(pid) }
    @apps&.each_value { |pid| ForkServer.stop(pid) }
    @forks&.close
    @links&.each_value(&:close)
    if passed? && @servers
      @nodes.each { |node| node.sql.close rescue nil }
      @servers.each_value { |srv| SoakClusters.destroy(srv) }
    elsif passed?
      @nodes.each { |node| node.sql.close rescue nil }
      @nodes.each { |node| H.drop(node.db, on: H.server) } # (its own connection: the shared one may be long gone, its server restarted)
    else
      @nodes.each { |node| node.sql.close rescue nil }
      @servers&.each_value { |srv| SoakClusters.stop(srv) }
      kept = @servers ? @servers.values.map { |srv| "#{srv.data} (pg_ctl -D ... start: port #{srv.port})" }.join(', ') : @nodes.map(&:db).join(', ')
      event("FAILED: databases kept (#{kept}); logs in #{@dir}")
    end
    @events&.close
  end

  test 'nodes under faults and load converge, every round' do
    minutes = ENV['SOAK'].to_f
    round = (ENV['SOAK_ROUND'] || 5).to_f * 60
    deadline = monotonic + minutes * 60
    number = 0
    while monotonic < deadline
      number += 1
      event("round #{number}: load and faults for #{round.round}s")
      run_round([ round, deadline - monotonic ].min)
      heal_and_verify(number)
    end
    assert_equal number, @counts['rounds verified']
    event("done: #{number} round(s); #{@counts.sort.map { |k, v| "#{k} #{v}" }.join(', ')}")
    puts "\nsoak: #{number} round(s), seed #{@seed}, #{@dir}\n  #{@counts.sort.map { |k, v| "#{k}: #{v}" }.join("\n  ")}"
  end

  private

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def profile = ENV['SOAK_PROFILE'].presence || 'short'

  def event(text)
    @events.puts("#{Time.now.strftime('%H:%M:%S.%L')} #{text}")
  end

  def count(key, n = 1) = @counts_lock.synchronize { @counts[key] += n }

  # a server's connection settings (SOAK_CLUSTERS: the soak's own user, trust)
  def on(server) = { host: '127.0.0.1', port: server.port, user: Etc.getpwuid.name }

  # the node's server (SOAK_CLUSTERS), else nil: the test server's
  def server_of(node) = @servers&.fetch(node.name)

  # a connection to the node's server, not to a database of its (closed
  # after): always its own (found: the fault thread and the long one on the
  # harness's one shared connection at once, the fault's query waiting for
  # good on a result the other had taken)
  def with_admin(node)
    conn = H.admin_on(server_of(node) ? on(server_of(node)) : H.server)
    yield conn
  ensure
    conn&.close
  end

  # the node's PostgreSQL, as its own connections reach it (socket or TCP);
  # a node not in the cluster now (d, out): refused
  def pg_socket(name)
    node = @nodes.find { |n| n.name == name } or raise Errno::ECONNREFUSED, name
    return server_of(node).socket if server_of(node)
    host, port = H.server[:host], (H.server[:port] || 5432).to_i
    if host && !host.start_with?('/')
      TCPSocket.new(host, port)
    else
      dir = host || @socket_dir
      UNIXSocket.new(File.join(dir, ".s.PGSQL.#{port}"))
    end
  end

  def peer_info(node)
    (server_of(node) ? on(server_of(node)) : H.server).merge(host: '127.0.0.1', port: "9#{ix(node)}", dbname: node.db).map { |k, v| "#{k}=#{v}" }.join(' ')
  end

  # a node's link to a peer, as a conninfo (for claims)
  def link_info(from, to) = peer_info(to).sub("port=9#{ix(to)}", "port=#{@links[[ ix(from), ix(to) ]].port}")

  def ix(node) = NAMES.index(node.name) + 1

  NAMES = %w[a b c d].freeze

  def start_replicator(node)
    ForkServer.stop(@replicators[node.name]) # (never two: a restart scheduled twice)
    ports = @links.to_h { |(from, to), link| [ [ from, to ], link.port ] }
    @replicators[node.name] = @forks.start(:replicator, node.name, node.conninfo, ports, ix(node), @dir, routing? ? ROUTING : nil, app?)
    start_app(node) if app? && !ForkServer.alive?(@apps[node.name])
  end

  def start_app(node)
    ForkServer.stop(@apps[node.name])
    ports = @links.to_h { |(from, to), link| [ [ from, to ], link.port ] }
    @apps[node.name] = @forks.start(:app, node.name, node.conninfo, ports, ix(node), @dir, ROUTING)
  end

  def app? = routing? && ENV['SOAK_APP'] != '0'

  COUNTER = '00000000-0000-4000-8000-00000000000c' # (a replicated table's id is a uuid: a text one wasn't attached, the counter on a alone)

  # the soak's own tables, replicated as the app's: a counter taken under
  # FOR UPDATE in on_primary blocks, and a row for each number taken
  APP_SQL = <<~SQL
    CREATE TABLE app.soak_counters (id uuid PRIMARY KEY, n bigint NOT NULL DEFAULT 0);
    CREATE TABLE app.soak_increments (id uuid PRIMARY KEY, seq bigint NOT NULL, primary_node text NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
  SQL

  # A cron job every minute, once for the cluster (§14.4): defined here, not
  # with the file (the suite loads this file and would count it in its own
  # cron tests), before the fork server forks (its children know it).
  def define_cron_job
    return if Object.const_defined?(:SoakCronJob)
    Object.const_set(:SoakCronJob, Class.new(ActiveJob::Base) do
      vs_cron '* * * * *'
      # The run logged once it commits: the soak's RunJob runs inside the
      # transaction that marks the job running, and a replicator killed before
      # that commit rolls the run back (the slot runs again). Logged at once,
      # a run rolled back and the next were two lines for one slot (found by
      # the soak: a slot "run twice" on a, the database holding one run).
      def perform
        run = "#{enqueued_at.utc.iso8601} #{ENV.fetch('SOAK_NODE')} #{Time.now.utc.iso8601(3)}"
        ActiveRecord.after_all_transactions_commit do
          File.open(File.join(ENV.fetch('SOAK_DIR'), 'cron-runs.log'), 'a') do |f|
            f.flock(File::LOCK_EX)
            f.puts(run)
          end
        end
      end
    end)
  end

  # A child of the fork server as a host app's process on node `me`:
  # ActiveRecord on its database, on_primary's connections to the primary
  # through this node's links (each a placeholder port, 9<index>, in
  # vs_nodes), the routing settings its replication.yml would give.
  def self.as_app!(name, conninfo, ports, me, dir, routing)
    ENV['SOAK_DIR'] = dir
    ENV['SOAK_NODE'] = name
    parts = conninfo.split.to_h { |kv| kv.split('=', 2) }
    ActiveRecord::Base.establish_connection(adapter: 'postgresql', host: parts['host'], port: parts['port']&.to_i, database: parts['dbname'],
                                            username: parts['user'], password: parts['password'], pool: 5)
    R::Primary.singleton_class.prepend(Module.new do
      define_method(:shard_for) { |node, info| super(node, info.gsub(/port=9(\d+)/) { "port=#{ports.fetch([ me, Regexp.last_match(1).to_i ])}" }) }
    end)
    R::Primary.settings = R::Routing::Settings.new(routing)
    ActiveJob::Base.queue_adapter = Inline.new # (a RunJob runs at once, in the replicator's turn, inside the transaction that starts it: killed partway, rolled back and run again)
    # every job claim's round, each node's answer, in claims-<node>.log (a
    # slot run twice is explained from them)
    claims_log = File.open(File.join(dir, "claims-#{name}.log"), 'a').tap { |f| f.sync = true }
    R::Claims.prepend(Module.new do
      define_method(:round) do |table, id, wanted, clock|
        super(table, id, wanted, clock).tap do |answers|
          claims_log.puts("#{Time.now.utc.strftime('%T.%L')} #{id} clock #{clock}: #{answers.map { |o, a| "#{o}=#{a[:status]}" }.join(' ')}") if wanted.key?(R::Schema::JOB_CLAIMS)
        end
      end
    end)
    # the locale files alone: the soak's databases have replication's tables
    # and the app's, not the gem's (admin.translations: every job failed on it)
    VueScaffold::Translations.singleton_class.prepend(Module.new do
      def prepare! = nil
      def record_missing(*) = nil
    end)
  end

  # Rails' inline adapter, a job for later dropped (TranslationsJob, a
  # missing translation's: refused by the inline adapter, it ended the process)
  class Inline < ActiveJob::QueueAdapters::InlineAdapter
    def enqueue_at(*) = nil
  end

  # a replicator, in a child of the fork server (see fork_server.rb)
  ForkServer.job(:replicator) do |name, conninfo, ports, me, dir, routing, app|
    log = File.join(dir, "replicator-#{name}.log")
    begin
      # the proxies' sockets, inherited: a copy left open here keeps a
      # connection the soak's proxy closed (a cut) open, with no FIN; its
      # client then waits for ever (found: a writer stuck for good). (The
      # fork server was made before the proxies: none now, kept as a guard.)
      ObjectSpace.each_object(BasicSocket) { |s| s.close rescue nil }
      Signal.trap('USR1') do # (a diagnosis: where every thread is)
        File.open(log, 'a') { |f| Thread.list.each { |t| f.puts("-- thread #{t.inspect}\n#{t.backtrace&.first(12)&.join("\n")}") } }
      end
      R::Sql.singleton_class.prepend(Module.new do
        define_method(:connect) { |info| super(info.gsub(/port=9(\d+)/) { "port=#{ports.fetch([ me, Regexp.last_match(1).to_i ])}" }) }
      end)
      logger = Logger.new(log)
      on_applied = nil
      if app
        # as the run task's: replicated jobs and cron, the alerts recorded
        as_app!(name, conninfo, ports, me, dir, routing)
        on_applied = lambda do
          ActiveRecord::Base.connection_pool.with_connection do
            R::Jobs.tick!
            R::Alerts.check!
          end
        rescue ActiveRecord::ActiveRecordError, PG::Error => e # (its database restarting: the next turn tries again)
          logger.info("[soak] on_applied: #{e.class}: #{e.message.lines.first&.strip}")
        end
      end
      replicator = R::Replicator.new(conninfo, logger: logger, poll: 2, keep_seconds: KEEP,
                                     routing: routing && R::Routing::Settings.new(routing), on_applied: on_applied)
      Signal.trap('TERM') { replicator.stop }
      replicator.run
    rescue Exception => e # rubocop:disable Lint/RescueException
      File.write(log, "#{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}\n", mode: 'a')
      # a replicator never ends on its own (kill -9 can't be rescued; TERM
      # is a stop): the round fails at once, saying so
      File.write(File.join(dir, 'replicator-exits.log'), "#{Time.now.strftime('%T.%L')} #{name}: #{e.class}: #{e.message.lines.first&.strip}\n", mode: 'a')
    end
  end

  # A node's app process: on_primary blocks, each taking the counter's next
  # number under FOR UPDATE and inserting a row with it (its id chosen here,
  # so the soak can look for it), a block every second or so. Each outcome
  # a line of primary-<node>.log: ok (committed: id, number, the primary,
  # when), unsure (the primary lost partway: perhaps committed), refused (no
  # primary within the timeout). Never ends on its own (app-exits.log if it does).
  ForkServer.job(:app) do |name, conninfo, ports, me, dir, routing|
    ObjectSpace.each_object(BasicSocket) { |s| s.close rescue nil }
    out = File.open(File.join(dir, "primary-#{name}.log"), 'a').tap { |f| f.sync = true }
    begin
      as_app!(name, conninfo, ports, me, dir, routing)
      random = Random.new
      pause = File.join(dir, 'app-paused')
      own = File.join(dir, "app-paused-#{name}") # (its database being replaced: an operator stops the app first)
      loop do
        if File.exist?(pause) || File.exist?(own) # (healed: the nodes converge, still; the load's writers stop too)
          sleep 0.5
          next
        end
        id = SecureRandom.uuid
        begin
          seq, primary = R.on_primary(timeout: 3000) do
            c = ActiveRecord::Base.connection
            n = c.select_value("SELECT n FROM app.soak_counters WHERE id = '#{COUNTER}' FOR UPDATE") or raise 'no counter on the primary'
            n = n.to_i + 1
            c.execute("UPDATE app.soak_counters SET n = #{n} WHERE id = '#{COUNTER}'")
            node = c.select_value('SELECT n.node FROM admin.vs_nodes n JOIN admin.vs_state s ON n.origin = s.origin')
            c.execute("INSERT INTO app.soak_increments (id, seq, primary_node) VALUES ('#{id}', #{n}, #{c.quote(node)})")
            [ n, node ]
          end
          out.puts("ok #{id} #{seq} #{primary} #{Time.now.utc.iso8601(3)}")
        rescue R::PrimaryLost => e
          out.puts("unsure #{id} #{Time.now.utc.iso8601(3)} #{e.class}")
        rescue R::NotExclusive
          out.puts("refused #{Time.now.utc.iso8601(3)}")
        rescue ActiveRecord::ActiveRecordError, PG::Error, SystemCallError => e # (its own database down, restarting, replaced: again)
          out.puts("error #{Time.now.utc.iso8601(3)} #{e.class}: #{e.message.lines.first&.strip}")
          ActiveRecord::Base.connection_handler.clear_all_connections! rescue nil
          sleep 1
        end
        sleep(random.rand(0.5..1.5))
      end
    rescue Exception => e # rubocop:disable Lint/RescueException
      File.write(File.join(dir, 'app-exits.log'), "#{Time.now.strftime('%T.%L')} #{name}: #{e.class}: #{e.message.lines.first&.strip} #{e.backtrace&.first}\n", mode: 'a')
    end
  end

  # the logs kept this long: the least the gem allows (3 days, as production
  # would): nothing is pruned within a soak (pruning: lifecycle_test). Or
  # SOAK_KEEP seconds, under it, to prune within the run (the log, the
  # tombstones, dropped tables' rows: a pass every 2 minutes); the gem's
  # floor set aside in this process and its forks only
  KEEP = (ENV['SOAK_KEEP'] || VueScaffold::Replication::MIN_KEEP).to_i
  if KEEP < VueScaffold::Replication::MIN_KEEP
    VueScaffold::Replication.singleton_class.send(:define_method, :check_keep!) { |*| nil }
    VueScaffold::Replication::Replicator.send(:remove_const, :PRUNE_EVERY)
    VueScaffold::Replication::Replicator.const_set(:PRUNE_EVERY, 120)
  end

  # the primary's settings, every node's the same (replication.yml's
  # primary): the defaults, the priority by name (d's too, when it's in)
  ROUTING = { 'priority' => NAMES, 'lease' => '10s', 'switch_after' => '15s', 'failback_after' => '5m', 'lock_max' => '5s' }.freeze

  def routing? = ENV['SOAK_ROUTING'] != '0'

  # whether the node's replicator should be running (stopped: its server
  # down, its database being replaced, d not joined yet or removed; d
  # leaving keeps it, to deliver what it wrote)
  def replicating?(node) = !%i[down replacing joining gone].include?(@offline[node.name])

  def replicator_alive?(node) = ForkServer.alive?(@replicators[node.name])

  # ---- a round: load on every node, faults among them ----

  def run_round(seconds)
    @stop = false
    FileUtils.rm_f(File.join(@dir, 'app-paused')) # (the app processes' blocks again)
    threads = @nodes.map { |node| Thread.new { write_loop(node) } }
    faults = Thread.new { fault_loop }
    long = profile == 'extended' ? Thread.new { long_loop } : nil
    @stopped_at = nil
    ends = monotonic + seconds
    while (left = ends - monotonic).positive?
      sleep [ left, 5 ].min
      check_threads!([ faults, long ] + threads)
    end
    @stopped_at = monotonic
    @stop = true
    # every thread ends within minutes of the stop (a fault's span, a rolling
    # deploy, a rejoin): one that doesn't is stuck, and the soak says where
    # instead of hanging
    finish = monotonic + JOIN_LIMIT
    # a node's database being rebuilt (a copy restored, then its join): the
    # time its size takes, up to REBUILD_LIMIT, as an operator would wait (the
    # 5-day soak's rejoin at 11.6 GB a node outgrew the 15 minutes)
    rebuilding = @offline.value?(:replacing)
    ([ faults, long ] + threads + (@pending || []) + @extra_writers).compact.each do |t|
      check_threads!([ faults, long ] + threads)
      limit = t.equal?(long) && rebuilding ? @stopped_at + REBUILD_LIMIT : finish
      next if t.join([ limit - monotonic, 0 ].max)
      dump_threads('stuck')
      flunk "the soak's own threads didn't end within #{t.equal?(long) && rebuilding ? REBUILD_LIMIT : JOIN_LIMIT}s of the round's end (stuck: #{t.inspect}); threads in #{@dir}/threads.txt"
    end
    @pending = []
    @extra_writers = []
  end

  JOIN_LIMIT = 900
  REBUILD_LIMIT = 3600 # (a rebuild under way when a round ends: its copy tried again until then)

  # Every few seconds of a round, and while it ends and converges: the soak
  # fails at once, saying where, when any of its own threads ended on an
  # error (a fault, a writer, a deploy, a rejoin, a scheduled restart), a
  # link failed, or a replicator ended on its own (it never should: it waits
  # out any fault). Expected errors are handled where they happen; anything
  # reaching here is a bug in the soak or the gem, never waited out for the
  # rest of the round.
  def check_threads!(threads = [])
    exits = File.join(@dir, 'replicator-exits.log')
    flunk "a replicator ended on its own (a bug: it should wait out any fault):\n#{File.read(exits)}see #{@dir}/replicator-*.log" if File.exist?(exits)
    failures = @links.values.flat_map { |link| Array.new(link.failures.size) { link.failures.pop } }
    flunk "a link failed (the soak's proxy): #{failures.join('; ')}" if failures.any?
    app_exits = File.join(@dir, 'app-exits.log')
    flunk "an app process ended on its own:\n#{File.read(app_exits)}" if File.exist?(app_exits)
    two = Array.new(@primary_failures.size) { @primary_failures.pop }
    flunk "two primaries at once: #{two.join('; ')} (#{@dir})" if two.any?
    (threads + (@pending || []).dup + (@extra_writers || []).dup).compact.each do |t|
      next unless t.status.nil? # (nil: ended by an exception; false: ended as it should)
      begin
        t.join
      rescue Exception => e # rubocop:disable Lint/RescueException
        event("FAILED: a soak thread: #{e.class}: #{e.message.lines.first&.strip}")
        dump_threads("a thread failed: #{e.class}")
        raise
      end
    end
  end

  def dump_threads(why)
    File.open(File.join(@dir, 'threads.txt'), 'a') do |f|
      f.puts("== #{Time.now} #{why}")
      Thread.list.each { |t| f.puts("-- #{t.inspect}\n#{t.backtrace&.first(15)&.join("\n")}") }
    end
  end

  def write_loop(node)
    random = Random.new(@random.rand(1 << 30))
    conn = nil
    until @stop
      break if @offline[node.name] == :gone
      if @offline[node.name]
        sleep 1
        next
      end
      begin
        conn ||= R::Sql.connect(node.conninfo)
        # (a node's database lost waits for the write in progress: it's in
        # the ledger before the loss is looked at)
        @write_locks[node.name].synchronize { write(node, conn, random) unless @offline[node.name] }
        count('writes')
      rescue PG::ConnectionBad, PG::UnableToSend, PG::AdminShutdown, PG::CrashShutdown, PG::CannotConnectNow
        conn&.close rescue nil
        conn = nil
        count('writer reconnects')
        sleep 0.5
      rescue PG::Error => e
        kind = e.result&.error_field(PG::Result::PG_DIAG_SQLSTATE)
        count("refused #{kind}")
        File.write(File.join(@dir, "refused-#{kind}.log"), "#{node.name}: #{e.message.lines.first}", mode: 'a') if @counts["refused #{kind}"] < 50
        conn.execute('ROLLBACK') rescue nil
      end
      sleep(random.rand(0.01..0.06))
    end
  ensure
    conn&.close rescue nil
  end

  # a random row, through the primary key (ids are random)
  def pick(conn, table)
    conn.select_value("SELECT id FROM #{table} WHERE id >= gen_random_uuid() ORDER BY id LIMIT 1") || conn.select_value("SELECT id FROM #{table} ORDER BY id LIMIT 1")
  end

  # the parents a node holds at most (SOAK_ROWS): above it, the writes that
  # add rows remove them instead, so a long run's tables (and its checks,
  # its ledger, the cache) stop growing; children at most twice as many
  ROWS = (ENV['SOAK_ROWS'].presence || 500_000).to_i

  def full?(node, children: false)
    parents, kids = @sizes[node.name]
    children ? kids.to_i > ROWS * 2 : parents.to_i > ROWS
  end

  def write(node, conn, random)
    q = ->(v) { conn.quote(v) }
    roll = random.rand(100)
    roll = 55 if roll < 25 && full?(node) # (full: a delete instead of an insert)
    roll = 78 if (60...78).cover?(roll) && full?(node, children: true)
    case roll
    when 0...25
      a = random.rand(100)
      id = conn.select_value("INSERT INTO app.parents (name, n, tags, prefs, starts_on, ends_on, body) VALUES (#{q["p#{random.rand(1_000_000)}"]}, #{random.rand(1000)}, " \
                             "'[#{random.rand(9)}]', '{\"k#{random.rand(5)}\": #{random.rand(9)}}', #{a}, #{a + random.rand(50)}, " \
                             "#{random.rand(10).zero? ? "repeat('x', 3000)" : 'NULL'}) RETURNING id")
      @ledger_lock.synchronize { @ledger[:inserted][pack(id)] = node.name }
    when 25...55
      id = pick(conn, 'app.parents') or return
      set = case random.rand(6)
            when 0 then "name = #{q["n#{random.rand(1_000_000)}"]}"
            when 1 then "n = #{random.rand(1000)}"
            when 2 then "prefs = coalesce(prefs, '{}') || '{\"k#{random.rand(5)}\": #{random.rand(99)}}'" # merged by key
            when 3 then a = random.rand(100); "starts_on = #{a}, ends_on = #{a + random.rand(50)}" # a column group
            when 4 then "body = #{random.rand(2).zero? ? "repeat('y', #{2500 + random.rand(3000)})" : q['short']}" # large, by reference
            else
              return if extra_write(conn, random) # (the deploys' columns and tables)
              "tags = '[#{random.rand(9)}]'"
            end
      conn.execute("UPDATE app.parents SET #{set} WHERE id = '#{id}'")
    when 55...60
      id = pick(conn, 'app.parents') or return
      deleted = in_doubt([ id ]) { conn.select_value("DELETE FROM app.parents WHERE id = '#{id}' RETURNING id") }
      @ledger_lock.synchronize { @ledger[:deleted][pack(id)] = node.name } if deleted
    when 60...78
      id = pick(conn, 'app.parents') or return
      conn.execute("INSERT INTO app.children (parent_id, name) VALUES ('#{id}', #{q["c#{random.rand(1000)}"]})")
    when 78...84
      id = pick(conn, 'app.children') or return
      conn.execute("DELETE FROM app.children WHERE id = '#{id}'")
    when 84...86
      # (full: 30 of them deleted instead; else 30 parents a write in 50
      # outgrew the single deletes, and a long run's tables grew past
      # SOAK_ROWS: 1.9 million parents in the 5-day run)
      if full?(node) # (through the primary key, as pick: never a scan of the table; in the ledger, as single deletes)
        ids = conn.select_values('SELECT id FROM app.parents WHERE id >= gen_random_uuid() ORDER BY id LIMIT 30') # (first: known if the delete's reply is lost)
        return if ids.empty?
        gone = in_doubt(ids) { conn.select_values("DELETE FROM app.parents WHERE id IN (#{ids.map { |i| "'#{i}'" }.join(', ')}) RETURNING id") }
        @ledger_lock.synchronize { gone.each { |id| @ledger[:deleted][pack(id)] = node.name } }
        return
      end
      conn.execute('BEGIN')
      conn.execute("INSERT INTO app.parents (name, n) SELECT 'batch ' || g, g FROM generate_series(1, 30) g")
      id = conn.select_value("SELECT id FROM app.parents WHERE name = 'batch 1' ORDER BY id DESC LIMIT 1")
      conn.execute("INSERT INTO app.children (parent_id, name) SELECT '#{id}', 'batch child ' || g FROM generate_series(1, 20) g")
      conn.execute('COMMIT')
    when 86...96
      account(node, conn, random)
    else
      id = pick(conn, 'app.accounts') or return
      conn.execute("DELETE FROM app.accounts WHERE id = '#{id}'")
    end
  end

  # a write to what the rolling deploys made: a column of app.parents or a
  # row of a table, under the name it has on this node, once attached here
  # (an app's new code runs after its migrations). Text columns get text that
  # isn't a number now and then: a type change's USING makes it one, and a
  # node migrated can't take it from one not migrated yet until that one
  # migrates too (§13: that delivery pauses). False: nothing to write.
  def extra_write(conn, random)
    writable = @writable
    if random.rand(2).zero?
      return false if writable[:columns].empty?
      cols = conn.select_rows(<<~SQL)
        WITH k AS (SELECT admin.vs_attnums((SELECT num FROM admin.vs_tables WHERE name = 'app.parents')) AS m)
        SELECT a.attname, format_type(a.atttypid, a.atttypmod) FROM pg_attribute a, k
        WHERE a.attrelid = 'app.parents'::regclass AND a.attnum > 0 AND NOT a.attisdropped AND k.m ? a.attname
          AND a.attname = ANY('{#{writable[:columns].join(',')}}'::text[])
      SQL
      col, type = cols.sample(random: random)
      return false unless col
      id = pick(conn, 'app.parents') or return true
      n = random.rand(100_000)
      value = type == 'bigint' ? n : conn.quote(random.rand(4).zero? ? "v#{n}" : n.to_s)
      raced { conn.execute("UPDATE app.parents SET #{col} = #{value} WHERE id = '#{id}'") }
    else
      return false if writable[:tables].empty?
      table = conn.select_values("SELECT name FROM admin.vs_tables WHERE name = ANY('{#{writable[:tables].join(',')}}'::text[]) AND to_regclass(name) IS NOT NULL").sample(random: random)
      return false unless table
      raced do
        case random.rand(10)
        when 0...4 then conn.execute("INSERT INTO #{table} (name, n) VALUES (#{conn.quote("x#{random.rand(1000)}")}, #{random.rand(1000)})")
        when 4...7 then (id = pick(conn, table)) && conn.execute("UPDATE #{table} SET name = #{conn.quote("y#{random.rand(1000)}")}, n = #{random.rand(1000)} WHERE id = '#{id}'")
        else (id = pick(conn, table)) && conn.execute("DELETE FROM #{table} WHERE id = '#{id}'")
        end
      end
    end
    count('extra writes')
    true
  end

  # a write racing its node's migration (the name or type read, then the
  # migration committed), refused by the statement itself, as an app's old
  # code is mid-deploy. From a trigger (the replication's own): a failure.
  def raced
    yield
  rescue PG::UndefinedColumn, PG::UndefinedTable, PG::InvalidTextRepresentation => e
    raise if e.result&.error_field(PG::Result::PG_DIAG_CONTEXT).present?
    count('writes raced a migration')
  end

  # a unique login (a small pool: nodes cut off from each other take the same
  # ones, settled first-wins when they meet), claimed from the peers it reaches
  def account(node, conn, random)
    id = SecureRandom.uuid
    login = "user#{random.rand(300)}"
    email = random.rand(3).zero? ? "#{login}@example.org" : nil
    peers = (@nodes - [ node ]).reject { |other| %i[joining leaving gone].include?(@offline[other.name]) }.filter_map do |other|
      [ other.origin, R::Sql.connect("#{link_info(node, other)} connect_timeout=2") ]
    rescue PG::Error, KeyError # (KeyError: d removed meanwhile, its server gone with it: found by the soak test)
      nil
    end
    result = R::Claims.new(conn, peers).claim('app.accounts', id, { 'id' => id, 'login' => login, 'email' => email })
    if result.ok?
      conn.execute("INSERT INTO app.accounts (id, login, email) VALUES ('#{id}', #{conn.quote(login)}, #{conn.quote(email)})")
      count('accounts')
    else
      count('claims refused')
    end
  rescue PG::ConnectionBad, PG::UnableToSend, PG::AdminShutdown
    raise # (this node's own connection: the writer reconnects)
  rescue PG::Error
    count('claim errors')
  ensure
    peers&.each { |_, c| c.close rescue nil }
  end

  def fault_loop
    @pending = []
    until @stop
      sleep(@random.rand(3.0..12.0))
      break if @stop
      inject(@random.rand(100))
    end
  end

  def inject(roll)
    node = @nodes.sample(random: @random)
    case roll
    when 0...25
      return if @offline[node.name]
      ForkServer.stop(@replicators[node.name])
      down = @random.rand(1.0..15.0)
      event("kill -9 #{node.name}'s replicator; back in #{down.round}s")
      count('replicators killed')
      later(down) { start_replicator(node) if replicating?(node) }
    when 25...45
      link = @links.values.sample(random: @random)
      span = @random.rand(5.0..60.0)
      event("cut #{link.name} for #{span.round}s")
      count('links cut')
      link.hold(:cut)
      later(span) { link.release(:cut) }
    when 45...60
      span = @random.rand(20.0..120.0)
      links = @links.select { |(from, to), _| [ from, to ].include?(ix(node)) }.values
      event("#{node.name} cut off from the others for #{span.round}s (a regional split)")
      count('splits')
      links.each { |l| l.hold(:cut) }
      later(span) { links.each { |l| l.release(:cut) } }
    when 60...70
      link = @links.values.sample(random: @random)
      span = @random.rand(10.0..90.0)
      event("stall #{link.name} for #{span.round}s")
      count('links stalled')
      link.hold(:stall)
      later(span) { link.release(:stall) }
    when 70...78
      links = @links.select { |(from, _), _| from == ix(node) }.values
      span = @random.rand(30.0..120.0)
      event("#{node.name}'s links slow for #{span.round}s")
      count('slow links')
      links.each { |l| l.hold(:slow) }
      later(span) { links.each { |l| l.release(:slow) } }
    when 78...88
      if server_of(node) && @random.rand < 0.5
        return if @offline[node.name]
        down = @random.rand(2.0..30.0)
        event("#{node.name}'s server crashed (an immediate stop); started again in #{down.round}s")
        count('servers crashed')
        crash(node)
        later(down) { start_server(node) }
      else
        begin
          with_admin(node) { |c| c.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{node.db}' AND pid <> pg_backend_pid()") }
          event("every connection to #{node.name}'s database terminated (a database restart)")
          count('databases restarted')
        rescue PG::Error => e # (its server down: crashed a moment ago)
          event("#{node.name}'s connections not terminated: #{e.message.lines.first&.strip}")
        end
      end
    when 88...94
      return if @offline[node.name]
      event("#{node.name}: a 12,000-row transaction (delivered in parts)")
      count('large transactions')
      @pending << Thread.new do
        conn = nil
        # as the app's writes: only while the node serves, and never into
        # its database while it's being replaced (found: one inserted into a
        # copy mid-restore, before pg_restore made the capture triggers, was
        # never logged; later updates of its rows were held everywhere else
        # for good). The lock: a loss waits for it to finish.
        @write_locks[node.name].synchronize do
          next event("#{node.name}: the 12,000-row transaction not made (#{@offline[node.name]})") if @offline[node.name]
          conn = R::Sql.connect(node.conninfo)
          if full?(node)
            # (full: as large a delete, of rows large inserts made: those the ledger doesn't follow)
            gone = conn.select_value("WITH d AS (DELETE FROM app.parents WHERE id IN (SELECT id FROM app.parents WHERE name LIKE 'large %' LIMIT 12000) RETURNING 1) SELECT count(*) FROM d").to_i
            count('large deletes')
            event("#{node.name}: the large transaction a delete instead (full): #{gone} rows")
          else
            conn.execute("INSERT INTO app.parents (name, n) SELECT 'large ' || g, g FROM generate_series(1, 12000) g")
          end
        end
      rescue PG::Error => e
        event("large transaction on #{node.name}: #{e.message.lines.first&.strip}")
      ensure
        conn&.close
      end
    else
      return if @pending.any? { |t| t[:migration] && t.alive? }
      return if @last_deploy && monotonic - @last_deploy < DEPLOY_GAP
      id, what, kind, order = @deploy_lock.synchronize do
        sql, what, kind = next_migration
        next unless sql
        id = "m#{@migrations.size + 1}"
        @migrations[id] = { sql: sql, what: what }
        [ id, what, kind, @nodes.shuffle(random: @random) ]
      end
      return unless id
      @last_deploy = monotonic
      gaps = order.map { @random.rand(5.0..40.0) }
      event("rolling deploy #{id}: #{what}, on #{order.map(&:name).join(', ')}, #{gaps.map(&:round).join('s, ')}s apart")
      count('rolling deploys')
      count("rolling deploys: #{kind.to_s.tr('_', ' ')}")
      thread = Thread.new do
        order.zip(gaps).each do |n, gap|
          migrate(n, id)
          sleep gap
        end
      end
      thread[:migration] = true
      @pending << thread
    end
  end

  # the next rolling deploy's schema change, as an app's would be: [ sql,
  # what, kind ], and what the app's code writes from then on (@writable).
  # Under @deploy_lock.
  def next_migration
    cols = @schema[:columns]
    tables = @schema[:tables]
    kinds = []
    kinds += [ :add_column ] * 30 if cols.size < COLUMNS && @schema[:added] < ADDS
    kinds += [ :rename_column ] * 15 + [ :retype_column ] * 10 if cols.any?
    kinds += [ :drop_column ] * 15 if cols.size > 5
    kinds += [ :create_table ] * 10 if tables.size < TABLES
    kinds += [ :rename_table ] * 8 + [ :drop_table ] * 8 if tables.any?
    kind = kinds.sample(random: @random) or return
    key, item = (%i[rename_table drop_table].include?(kind) ? tables : cols).to_a.sample(random: @random)
    name = item && item[:names].last
    renamed = item && "#{key}_r#{item[:names].size}"
    sql, what = case kind
                when :add_column
                  key = "extra_#{@schema[:added] += 1}"
                  cols[key] = { names: [ key ], type: 'text' }
                  [ "ALTER TABLE app.parents ADD COLUMN #{key} text", "column #{key} added" ]
                when :rename_column
                  item[:names] << renamed
                  [ "ALTER TABLE app.parents RENAME COLUMN #{name} TO #{renamed}", "column #{name} renamed #{renamed}" ]
                when :drop_column
                  cols.delete(key)
                  [ "ALTER TABLE app.parents DROP COLUMN #{name}", "column #{name} dropped" ]
                when :retype_column
                  if item[:type] == 'text'
                    item[:type] = 'bigint'
                    [ "ALTER TABLE app.parents ALTER COLUMN #{name} TYPE bigint USING nullif(regexp_replace(#{name}, '[^0-9]', '', 'g'), '')::bigint", "column #{name} text to bigint" ]
                  else
                    item[:type] = 'text'
                    [ "ALTER TABLE app.parents ALTER COLUMN #{name} TYPE text", "column #{name} bigint to text" ]
                  end
                when :create_table
                  key = "xt_#{@schema[:created] += 1}"
                  tables[key] = { names: [ key ] }
                  [ "CREATE TABLE app.#{key} (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, n bigint)", "table app.#{key} created" ]
                when :rename_table # (its primary key's index too, as rename_table does)
                  item[:names] << renamed
                  [ "ALTER TABLE app.#{name} RENAME TO #{renamed}; ALTER INDEX app.#{name}_pkey RENAME TO #{renamed}_pkey", "table app.#{name} renamed app.#{renamed}" ]
                when :drop_table
                  tables.delete(key)
                  [ "DROP TABLE app.#{name}", "table app.#{name} dropped" ]
                end
    @writable = { columns: cols.values.flat_map { |c| c[:names] },
                  tables: tables.values.flat_map { |t| t[:names].map { |n| "app.#{n}" } } }.freeze
    [ sql, what, kind ]
  end

  # the deploys' columns of app.parents at once, at most: the 5-day run's 556
  # (a column added every deploy, none dropped) by its third day made every
  # applied change cost ever more, a column map and an UPDATE as wide
  COLUMNS = 40
  ADDS = 600 # columns added in a run, at most (PostgreSQL's 1,600 counts dropped ones)
  TABLES = 3 # the deploys' tables at once, at most
  # a rolling deploy at most this often (seconds): about 100 a day
  DEPLOY_GAP = (ENV['SOAK_DEPLOY_GAP'].presence || 900).to_f

  # ---- the extended profile: long outages, one at a time ----

  def long_loop
    forced = ENV['SOAK_LONG']&.to_i # (one scenario only, sooner: trying it out)
    until @stop
      wait(forced ? @random.rand(15.0..45.0) : @random.rand(60.0..300.0)) or break
      node = @nodes.sample(random: @random)
      case forced || @random.rand(8)
      when 0
        span = @random.rand(900.0..2700.0)
        links = @links.select { |(from, to), _| [ from, to ].include?(ix(node)) }.values
        event("LONG: #{node.name} cut off for #{(span / 60).round} min, both sides writing")
        count('long splits')
        hold(span, links, :cut, alerting: node)
      when 1
        span = @random.rand(300.0..1200.0)
        event("LONG: all three cut off from each other for #{(span / 60).round} min")
        count('three-way splits')
        hold(span, @links.values, :cut)
      when 2
        span = @random.rand(1200.0..3600.0)
        event("LONG: #{node.name} down for #{(span / 60).round} min (serving no one, replicator stopped)")
        count('nodes down')
        @offline[node.name] = :down
        ForkServer.stop(@replicators[node.name])
        crash(node) if server_of(node) # (its server off too: a machine down)
        links = @links.select { |(from, to), _| [ from, to ].include?(ix(node)) }.values
        hold(span, links, :cut, alerting: node)
        start_server(node)
        @offline.delete(node.name)
        start_replicator(node)
        event("LONG: #{node.name} back")
      when 3
        link = @links.values.sample(random: @random)
        span = @random.rand(120.0..300.0)
        event("LONG: #{link.name} flapping for #{(span / 60).round} min")
        count('flapping links')
        finish = monotonic + span
        down = false
        while monotonic < finish && !@stop
          down ? link.release(:cut) : link.hold(:cut)
          down = !down
          sleep @random.rand(1.0..5.0)
        end
        link.release(:cut) if down
      when 5
        rejoin(node)
      when 6
        restart_all
      when 7
        @nodes.any? { |n| n.name == 'd' } ? remove_node : add_node
      else
        link = @links.values.sample(random: @random)
        span = @random.rand(600.0..1800.0)
        event("LONG: #{link.name} (one way) cut for #{(span / 60).round} min")
        count('one-way cuts')
        hold(span, [ link ], :cut)
      end
    end
  end

  # SOAK_SKEW: node a's clock that many ms ahead, c's as far behind, b's right
  # (vs.clock_offset_ms, for the database's sessions from now on)
  def skew!(node)
    skew = ENV['SOAK_SKEW'].to_i
    return if skew.zero?
    offset = { 'a' => skew, 'b' => 0, 'c' => -skew, 'd' => 0 }.fetch(node.name)
    with_admin(node) { |c| c.execute("ALTER DATABASE #{node.db} SET vs.clock_offset_ms = '#{offset}'") }
    event("#{node.name}'s clock #{offset.positive? ? 'ahead' : 'behind'} by #{offset.abs} ms") unless offset.zero?
  end

  # Every node restarted at once (a provider's maintenance, a bad config
  # pushed everywhere): replicators stopped, servers stopped (SOAK_CLUSTERS:
  # crashed; else their connections ended), then each back after the other
  # in a random order, seconds to minutes apart.
  def restart_all
    order = @nodes.shuffle(random: @random)
    gaps = order.map { @random.rand(5.0..120.0) }
    event("LONG: every node restarted; back in the order #{order.map(&:name).join(', ')}, #{gaps.map(&:round).join('s, ')}s apart")
    count('whole-cluster restarts')
    @nodes.each do |node|
      @offline[node.name] = :down
      ForkServer.stop(@replicators[node.name])
      if server_of(node)
        crash(node)
      else
        with_admin(node) { |c| c.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{node.db}' AND pid <> pg_backend_pid()") }
      end
    end
    order.zip(gaps).each do |node, gap|
      sleep gap
      start_server(node)
      @offline.delete(node.name)
      start_replicator(node)
      event("LONG: #{node.name} back (whole-cluster restart)")
    end
  end

  # A node's database lost: a copy of a live node's (pg_dump, writes going
  # on), restored in its place, and the node rejoins under its name (§12.3:
  # a new origin; the old one gone).
  def rejoin(node)
    seed = (@nodes - [ node ]).reject { |n| @offline[n.name] }.sample(random: @random) or return
    # one join at a time is the gem's to enforce now (§12.2): join! refuses
    # until every node agrees on membership, and is tried again, as an
    # operator would (the soak used to wait for agreement itself, and once
    # took a failed check for agreement)
    event("LONG: #{node.name}'s database lost; a copy of #{seed.name}'s taken under load, and #{node.name} rejoins")
    count('rejoins')
    @offline[node.name] = :replacing
    FileUtils.touch(File.join(@dir, "app-paused-#{node.name}")) # (its app stopped while its database is replaced: mid-restore, on_primary there took it for a cluster of one)
    sleep 5 if app? # (a block under way finishes)
    ForkServer.stop(@replicators[node.name])
    @write_locks[node.name].synchronize { ledger_loss(node) } # (its replicator gone: nothing more leaves it)
    copy_and_join(node, seed)
    @increments[:replaced] << [ node.name, Time.now.utc ] if app? # (blocks on it until then, as primary, went with its database)
    FileUtils.rm_f(File.join(@dir, "app-paused-#{node.name}"))
    event("LONG: #{node.name} rejoined as origin #{node.origin}")
  rescue StandardError => e
    event("LONG: rejoining #{node.name} failed: #{e.class}: #{e.message.lines.first&.strip}")
    raise
  end

  # node's database made a copy of seed's (pg_dump under load), its deploys
  # run, and the node joined under its name through seed (the others reached
  # through its links); then the deploys that came meanwhile, and its
  # replicator started. Shared by a rejoin and d's first join.
  def copy_and_join(node, seed)
    # the other nodes reached as the node would: through its links (faults and all)
    via_links = ->(info) { R::Sql.connect("#{info.gsub(/port=9(\d+)/) { "port=#{@links.fetch([ ix(node), Regexp.last_match(1).to_i ]).port}" }} connect_timeout=5") }
    # an operator waits while the network is this unsettled (faults every few
    # seconds: one of the node's links is nearly always cut): tried again
    # while the round's faults go on, and for 10 minutes after they stop; a
    # copy that grew too old meanwhile is taken again
    state = nil
    until state
      dump = File.join(@dir, "copy-of-#{seed.name}.dump")
      begin
        # (the history left out, as the deploy's copies: COPY_SKIP_DATA)
        system('pg_dump', '-Fc', *R.copy_skip_data.map { |t| "--exclude-table-data=#{t}" }, '-f', dump, '-d', seed.conninfo, exception: true, err: File.join(@dir, 'copy.log'))
        node.sql.close rescue nil
        with_admin(node) do |c|
          c.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{node.db}' AND pid <> pg_backend_pid()")
          c.execute("DROP DATABASE IF EXISTS #{node.db}")
          c.execute("CREATE DATABASE #{node.db}")
        end
        skew!(node)
        # (-j: in parallel; --exit-on-error: a connection lost is a failure at once, retried, not
        # every statement after it failing; found by the 5-day soak: a restore ran on that way)
        system('pg_restore', '--no-owner', '--exit-on-error', '-j', '4', '-d', node.conninfo, dump, exception: true, err: File.join(@dir, 'copy.log'))
      rescue RuntimeError, PG::Error => e # (a fault ended the dump's or the restore's connection: copied again)
        raise if @stopped_at && monotonic > @stopped_at + REBUILD_LIMIT - 600 # (a last try's time left within the wait)
        event("LONG: copying #{seed.name} for #{node.name} failed (#{e.message}); again")
        count('copies failed')
        sleep 5
        next
      end
      node.sql = R::Sql.connect(node.conninfo)
      # the node's code is what it was: its deploy runs the migrations the copy
      # lacks (a seed behind in a rolling deploy), before join (runbook 5.4)
      (@deployed[node.name] - migrations_of(node)).each { |id| migrate(node, id, rebuild: true) }
      begin
        seed_conn = R::Sql.connect(seed.conninfo)
        # (the copy's connection anew each time: a fault may have ended it)
        node.sql.close rescue nil
        node.sql = R::Sql.connect(node.conninfo)
        state = R::Node.join!(node.sql, node: node.name, seed: seed_conn, conninfo: peer_info(node), connect: via_links,
                                        confirm: 120, keep_seconds: KEEP)
      rescue ArgumentError => e
        event("LONG: #{node.name}'s copy too old to join (#{e.message.lines.first&.strip[0, 80]}); copied again")
        count('copies taken again')
        raise if @stopped_at && monotonic > @stopped_at + REBUILD_LIMIT - 600 # (a last try's time left within the wait)
      rescue R::Refused, PG::Error => e
        raise if @stopped_at && monotonic > @stopped_at + REBUILD_LIMIT - 600 # (a last try's time left within the wait)
        event("LONG: #{node.name}'s join refused (#{e.message.lines.first&.strip}); again in 20s")
        count('joins refused')
        sleep 20
        retry
      ensure
        seed_conn&.close
      end
    end
    node.origin = state[:origin]
    # the deploys that came while it rejoined (each skipped it), before it
    # counts as back: the next deploy finds it online
    loop do
      missing = @deploy_lock.synchronize do
        (@deployed[node.name] - migrations_of(node)).tap { |m| @offline.delete(node.name) if m.empty? }
      end
      break if missing.empty?
      missing.each { |id| migrate(node, id, rebuild: true) }
    end
    start_replicator(node)
  end

  # ---- a fourth node: joins (a copy of a live node's, taken under load) and
  # stays for rounds, faults and all; later leaves: its writes stopped (traffic
  # routed away), drained (every node holding all it wrote, Node.drain!), and
  # removed; its database dropped ----

  def add_node
    seed = @nodes.reject { |n| @offline[n.name] }.sample(random: @random) or return
    event("LONG: d joins: a copy of #{seed.name}'s taken under load")
    count('nodes added')
    if @servers
      @server_lock.synchronize { @servers['d'] = SoakClusters.create(File.join(@dir, 'clusters'), 'd') }
    else
      H.drop("#{H::PREFIX}_d", on: H.server) # (its own connection: see with_admin)
    end
    with_admin_on = @servers ? on(@servers['d']) : H.server
    d = H::Node.new(name: 'd', db: "#{H::PREFIX}_d", conninfo: H.conninfo("#{H::PREFIX}_d", on: with_admin_on), origin: nil, sql: nil)
    @write_locks.delete('d')
    @offline['d'] = :joining
    # its deploy: every migration deployed anywhere so far; a deploy starting
    # from now on finds it among the nodes (and leaves the migration to its join)
    @deploy_lock.synchronize do
      @deployed['d'] = @migrations.keys
      @nodes += [ d ]
    end
    with_admin(d) { |c| c.execute("CREATE DATABASE #{d.db}") } # (dropped again and made by the copy)
    @extra_writers << Thread.new { write_loop(d) }
    copy_and_join(d, seed)
    event("LONG: d joined as origin #{d.origin}")
  rescue StandardError => e
    event("LONG: adding d failed: #{e.class}: #{e.message.lines.first&.strip}")
    raise
  end

  def remove_node
    d = @nodes.find { |n| n.name == 'd' } or return
    return if @offline['d'] # (mid-fault: left for the next time)
    asker = @nodes.reject { |n| n.equal?(d) || @offline[n.name] }.sample(random: @random) or return
    event("LONG: d leaves: its writes stopped, drained (asked from #{asker.name}), removed")
    count('nodes removed')
    @offline['d'] = :leaving
    @write_locks['d'].synchronize { nil } # (the write in progress: done, acknowledged)
    via_links = ->(info) { R::Sql.connect("#{info.gsub(/port=9(\d+)/) { "port=#{@links.fetch([ ix(asker), Regexp.last_match(1).to_i ]).port}" }} connect_timeout=5") }
    begin
      conn = R::Sql.connect(asker.conninfo)
      R::Node.drain!(conn, 'd', connect: via_links, wait: 120, poll: 5)
      R::Node.remove!(conn, 'd')
    rescue R::Refused, PG::Error => e
      raise if @stopped_at && monotonic > @stopped_at + 600
      event("LONG: d not drained yet (#{e.message.lines.first&.strip}); again in 20s")
      count('drains waited')
      sleep 20
      retry
    ensure
      conn&.close
    end
    # its replicator stopped, the removal everywhere, then the node out of the soak
    @offline['d'] = :gone
    ForkServer.stop(@replicators['d'])
    ForkServer.stop(@apps['d']) if @apps
    @replicators.delete('d')
    @deploy_lock.synchronize { @nodes -= [ d ] }
    d.sql&.close rescue nil
    if @servers
      @server_lock.synchronize { SoakClusters.destroy(@servers.delete('d')) }
    else
      H.drop(d.db, on: H.server)
    end
    event("LONG: d removed")
  rescue StandardError => e
    event("LONG: removing d failed: #{e.class}: #{e.message.lines.first&.strip}")
    raise
  end

  # links held in a mode for span (or until the round ends)
  # (alerting: the node's alerts looked at once it has been out of reach past
  # the alert's threshold, if the fault lasts that long)
  def hold(span, links, mode, alerting: nil)
    links.each { |l| l.hold(mode) }
    after = R::Alerts::UNREACHABLE + 90
    if alerting && span > after + 30
      wait(after) and expect_alert(alerting)
      wait(span - after)
    else
      wait(span)
    end
  ensure
    links.each { |l| l.release(mode) }
  end

  def wait(seconds)
    finish = monotonic + seconds
    sleep 1 while monotonic < finish && !@stop
    !@stop
  end

  # SOAK_CLUSTERS: the node's server stopped at once (nothing flushed but the
  # WAL), and started again (recovery); one at a time per server
  def crash(node)
    @server_lock.synchronize { SoakClusters.crash(server_of(node)) }
  end

  def start_server(node)
    return unless server_of(node)
    @server_lock.synchronize { SoakClusters.start(server_of(node)) unless server_of(node).up? }
  rescue RuntimeError => e
    event("#{node.name}'s server didn't start (#{e.message}); again")
    sleep 2
    retry
  end

  def later(seconds, &block)
    @pending << Thread.new do
      sleep seconds
      block.call
    end
  end

  # each node runs its own migration, capture off, then attach (§13); the
  # migrations a database has run are in it (public.soak_migrations, as
  # Rails' schema_migrations: not replicated, carried by a copy)
  # (a connection of its own each time, tried again: a fault may end any
  # connection, and node.sql was once ended mid-rejoin, failing the soak)
  def migrations_of(node)
    conn = R::Sql.connect(node.conninfo)
    conn.select_value("SELECT to_regclass('public.soak_migrations')") ? conn.select_values('SELECT id FROM public.soak_migrations') : []
  rescue PG::Error => e
    conn&.close
    conn = nil
    raise if @stopped_at && monotonic > @stopped_at + 600
    event("#{node.name}: reading its columns failed: #{e.message.lines.first&.strip}; retried")
    sleep 2
    retry
  ensure
    conn&.close
  end

  # rebuild: from rejoin itself. Otherwise a deploy to a node whose database
  # is being replaced is left to its rejoin (runbook: deploy, then join; a
  # deploy mid-restore wrote into the database pg_restore was filling, and one
  # waiting for the rejoin deadlocked: the rejoin waits for every node's
  # membership to agree, and a node behind this deploy can't take the
  # membership changes until the deploy reaches it); a deploy waits while
  # the node's server is down, then runs as the next deploy would
  def migrate(node, id, rebuild: false)
    migration = @migrations.fetch(id)
    unless rebuild
      sleep 1 while @offline[node.name] == :down
      left = @deploy_lock.synchronize { (@deployed[node.name] |= [ id ]) if %i[replacing joining].include?(@offline[node.name]) }
      return event("#{node.name}: #{id} left to its (re)join (its database being made)") if left
      return event("#{node.name}: #{id} not deployed (it's leaving)") if %i[leaving gone].include?(@offline[node.name])
    end
    conn = R::Sql.connect(node.conninfo)
    conn.execute("SET vs.capture = 'off'")
    conn.execute('CREATE TABLE IF NOT EXISTS public.soak_migrations (id text PRIMARY KEY)')
    # (run already: a copy of a node ahead of this one's code)
    ran = conn.select_value("SELECT 1 FROM public.soak_migrations WHERE id = '#{id}'")
    unless ran
      # as a Rails migration (Replication::Migrating): the change and its
      # tables' attach in one transaction, then db:migrate's attach
      conn.execute('BEGIN')
      R.migrating(conn, schemas: %w[app], local_columns: LOCAL_COLUMNS) do
        conn.execute(migration[:sql])
        conn.execute("INSERT INTO public.soak_migrations (id) VALUES ('#{id}')")
      end
      conn.execute('COMMIT')
    end
    R.attach_all!(conn, schemas: %w[app], local_columns: LOCAL_COLUMNS)
    @deploy_lock.synchronize { @deployed[node.name] |= [ id ] }
    event("#{node.name}: #{id} #{ran ? 'in its copy already' : 'migrated'}: #{migration[:what]}")
  rescue PG::Error => e
    event("#{node.name}: migrating #{id} failed: #{e.message.lines.first&.strip}; retried")
    conn&.close rescue nil
    conn = nil
    sleep 2
    retry
  ensure
    conn&.close
  end

  # ---- healed: converged? the same everywhere? ----

  # writes the load expects refused now and then: a child of a parent deleted
  # meanwhile, a deadlock between its own writers, a node mid-rejoin. Any
  # other refusal is the replication refusing the app's writes: a failure
  # (found: 115,211 inserts refused once a table passed 50 columns, counted
  # and not noticed)
  EXPECTED_REFUSALS = %w[23503 40P01 VS503].freeze

  def heal_and_verify(number)
    unexpected = @counts.keys.grep(/\Arefused /).map { |k| k.delete_prefix('refused ') } - EXPECTED_REFUSALS
    if unexpected.any?
      samples = unexpected.map { |kind| File.readlines(File.join(@dir, "refused-#{kind}.log")).first.to_s.strip rescue kind }
      flunk "round #{number}: the app's writes refused: #{unexpected.map { |k| "#{k} (#{@counts["refused #{k}"]})" }.join(', ')}: #{samples.join(' / ')}"
    end
    FileUtils.touch(File.join(@dir, 'app-paused')) # (converging: their blocks paused, as the load's writers stop)
    sleep 5 if app? # (a block under way finishes: its timeout is 3 s)
    @offline.clear
    @nodes.each { |node| start_server(node) }
    @links.each_value(&:reset!)
    @nodes.each { |node| start_replicator(node) unless replicator_alive?(node) }
    if routing? && @deploys.rand < DEPLOY_AT_HEAL
      # a deploy: every replicator restarted at once, the databases up (each
      # catching up until it reaches a peer, up to a minute, §15)
      @nodes.each { |node| ForkServer.stop(@replicators[node.name]) }
      @nodes.each { |node| start_replicator(node) }
      event("round #{number}: every replicator restarted at once (a deploy)")
      count('deploys at heal')
    end
    @nodes.each do |node|
      node.sql.close rescue nil
      node.sql = R::Sql.connect(node.conninfo)
    end
    event("round #{number}: healed; converging")
    started = monotonic
    stable = 0
    last = nil
    limit = nil
    until stable >= 3
      check_threads!
      state = convergence
      limit ||= CONVERGE + (CONVERGE_PER_TRANSACTION * lacking(state)).round # (the backlog as healed)
      stable = state == last && state[:converged] ? stable + 1 : 0
      last = state
      if monotonic - started > limit
        diagnose(state)
        flunk "round #{number}: not converged after #{limit}s: #{state.inspect} (#{@dir})"
      end
      sleep 2
    end
    event("round #{number}: converged in #{(monotonic - started).round}s (of #{limit}); #{state_counts}")
    converged_at = monotonic
    @nodes.combination(2).each do |a, b|
      id = R::Consistency.check!(a.sql, peers: [ [ b.origin, b.name, b.conninfo ] ], connect: ->(info) { R::Sql.connect(info) }, settle: -> { true }).first
      state, rows, mismatches, detail, error = a.sql.select_rows("SELECT state, rows, mismatches, detail, error FROM admin.vs_checks WHERE id = '#{id}'").first
      event("round #{number}: check #{a.name}-#{b.name}: #{state}, #{rows} rows#{", #{mismatches} mismatch(es): #{detail}" if mismatches.to_i.positive?}#{" #{error}" if error}")
      next if state == 'ok'
      diagnose(convergence)
      flunk "round #{number}: #{a.name} and #{b.name} differ: #{state} #{error} #{detail} (#{@dir})"
    end
    snapshots = @nodes.map { |node| H.snapshot(node) }
    unless snapshots.uniq.size == 1
      diagnose(convergence)
      flunk "round #{number}: the snapshots differ (#{@dir})"
    end
    ledger_check(number)
    primary_check(number, converged_at)
    if app?
      cron_check(number, converged_at)
      increments_check(number)
    end
    expect_no_alerts(number)
    flunk "round #{number}: #{@alert_misses.join('; ')} (#{@dir})" if @alert_misses.any?
    count('rounds verified')
  end

  # ---- alerts (§15) ----

  # node out of reach past the threshold: every other node alerts about it
  # (unreachable, or paused/lacking). A miss is a failure at the round's end.
  def expect_alert(node)
    (@nodes - [ node ]).each do |other|
      next if @offline[other.name]
      conn = R::Sql.connect("#{other.conninfo} connect_timeout=5")
      alerts = R::Alerts.current(conn)
      hit = alerts.keys.find { |k| k.end_with?(":#{node.name}") }
      event("alerts on #{other.name}, #{node.name} out of reach: #{hit ? "#{hit}: #{alerts[hit]}" : "none for it (#{alerts.keys.join(', ')})"}")
      count('alerts seen')
      @alert_misses << "#{other.name} didn't alert about #{node.name} (#{alerts.keys.join(', ').presence || 'none'})" unless hit
    rescue PG::Error => e
      event("alerts on #{other.name}: out of reach (#{e.message.lines.first&.strip})")
    ensure
      conn&.close
    end
  end

  # healed and converged: no alert left on any node (looked at for a minute:
  # one cleared by the replicator's next contact)
  def expect_no_alerts(number)
    left = nil
    12.times do
      left = @nodes.to_h { |node| [ node.name, unexpected_alerts(node) ] }.reject { |_, a| a.empty? }
      break if left.empty?
      sleep 5
    end
    count('clock alerts as expected') if left.empty? && ENV['SOAK_SKEW'].to_i >= R::Clock::ALERT_MS
    return if left.empty?
    flunk "round #{number}: alerts left after converging (or a clock alert missing): #{left.map { |n, a| "#{n}: #{a.values.join('; ')}" }.join(' / ')} (#{@dir})"
  end

  # A node's alerts but those its clock should raise (SOAK_SKEW: a and c off
  # from the others' median, §5.3; splits whose clocks were apart, a day, §5.4),
  # and any of those missing. Without skew no clock alert is expected at all.
  def unexpected_alerts(node)
    alerts = routing_expected(R::Alerts.current(node.sql))
    skew = ENV['SOAK_SKEW'].to_i
    return alerts if skew.zero?
    alerts = alerts.reject { |key, _| key.start_with?('clock_split:') }
    key = skew >= R::Clock::FAULT_MS ? 'clock_fault' : 'clock' if skew >= R::Clock::ALERT_MS
    return alerts if key.nil? || %w[b d].include?(node.name)
    return alerts.merge('missing' => "no #{key} alert for #{node.name}'s clock, #{skew} ms off") unless alerts.key?(key)
    alerts.except(key)
  end

  # ---- the primary (replication-routing.md) ----

  DEPLOY_AT_HEAL = (ENV['SOAK_DEPLOY'].presence || 0.25).to_f
  PRIMARY_BACK = 120 # converged: a primary backed by a majority within this (seconds)

  # node name => [vote (an origin), exclusive?], each node's own judgement in
  # its own database's clock; a node out of reach left out
  def votes(conns)
    @nodes.dup.each_with_object({}) do |node, votes|
      next if @offline[node.name]
      begin
        conn = conns[node.name] ||= R::Sql.connect("#{node.conninfo} connect_timeout=2").tap { |c| c.execute("SET statement_timeout = '2s'") }
        vote, held = conn.select_rows('SELECT vote, exclusive_until > now() FROM admin.vs_state').first
        votes[node.name] = [ vote&.to_i, [ true, 't' ].include?(held) ]
      rescue PG::Error, SystemCallError
        conns.delete(node.name)&.close rescue nil
      end
    end
  end

  # the primary a majority of the nodes is exclusive for (an origin), or nil
  def majority_primary(votes)
    exclusive = votes.values.select(&:last).map(&:first)
    primary = exclusive.tally.max_by(&:last)
    primary && primary.last * 2 > @nodes.size ? primary.first : nil
  end

  def node_of(origin) = @nodes.find { |node| node.origin == origin }&.name || "origin #{origin}"

  # Every second, every node's vote and whether it's exclusive: two nodes
  # exclusive at once for different primaries is what routing must never
  # allow (§5), and fails the soak at once. A sample isn't atomic, but a
  # switch leaves the old primary's lease run out well before the new one's
  # first exclusive moment (switch_after is lease + lock_max at least), far
  # longer than a sample takes. Also counted: the samples with a primary.
  def primary_loop
    conns = {}
    loop do
      votes = votes(conns)
      exclusive = votes.select { |_, (_, held)| held }
      if exclusive.values.map(&:first).uniq.size > 1
        text = exclusive.map { |name, (vote, _)| "#{name} exclusive for #{node_of(vote)}" }.join(', ')
        @primary_failures << text
        event("FAILED: two primaries at once: #{text}")
      end
      term!(exclusive.values.map(&:first).uniq.first)
      count('primary samples')
      count('primary samples with a primary') if majority_primary(votes)
      sleep 1
    rescue StandardError => e # (never ends: a sample missed is no failure)
      event("primary monitor: #{e.class}: #{e.message.lines.first&.strip}")
      sleep 1
    end
  end

  # Healed and converged: a primary backed by a majority within PRIMARY_BACK
  # (every node caught up: none catching up, §3.2). A node still on another
  # vote (cut off in a split, it chose itself) joins at failback.
  def primary_check(number, converged_at)
    return unless routing?
    conns = {}
    loop do
      votes = votes(conns)
      if (primary = majority_primary(votes))
        event("round #{number}: primary #{node_of(primary)} #{(monotonic - converged_at).round}s after converging; votes #{votes.map { |name, (vote, held)| "#{name}: #{vote ? node_of(vote) : 'none'}#{' (exclusive)' if held}" }.join(', ')}")
        count('primaries after heal')
        return
      end
      if monotonic - converged_at > PRIMARY_BACK
        flunk "round #{number}: no primary #{PRIMARY_BACK}s after converging: #{votes.map { |name, (vote, held)| "#{name} votes #{vote ? node_of(vote) : 'none'}#{', exclusive' if held}" }.join('; ')} (#{@dir})"
      end
      sleep 1
    end
  ensure
    conns&.each_value { |c| c.close rescue nil }
  end

  # A node's alerts but the routing ones that are right: even_members while
  # d is in (four nodes); no_majority and primary_disagree on a node still on
  # its own vote after a split, while a majority has a primary (it joins at
  # failback, §3.2).
  def routing_expected(alerts)
    return alerts unless routing?
    alerts = alerts.except('even_members') if @nodes.size.even?
    return alerts unless alerts.key?('no_majority') || alerts.key?('primary_disagree')
    conns = {}
    primary = majority_primary(votes(conns))
    conns.each_value { |c| c.close rescue nil }
    return alerts unless primary
    count('routing alerts until failback')
    alerts.except('no_majority', 'primary_disagree')
  end

  # The monitor's sample: the primary some node is exclusive for (an origin),
  # or nil. A term is a run of samples on the same primary with none between;
  # the last one open.
  def term!(primary)
    now = Time.now.utc
    @terms_lock.synchronize do
      current = @terms.last
      if primary && current && current[0] == primary && current[3]
        current[2] = now
      else
        current[3] = false if current # (closed)
        @terms << [ primary, now, now, true ] if primary
      end
      @terms.shift while @terms.size > 10_000
    end
  end

  # the term (its index) that holds `at` with a margin each side, or nil
  def term_of(at)
    @terms_lock.synchronize { @terms.index { |p, from, to, _| at >= from - 1 && at <= to + 1 } }
  end

  CRON_BACK = 180 # converged: a cron slot after that run within this (seconds)

  # Replicated cron (§14.4): no slot ran twice anywhere (each run in
  # cron-runs.log, kept whatever becomes of a database), and one after the
  # convergence ran within CRON_BACK.
  def cron_check(number, converged_at)
    log = File.join(@dir, 'cron-runs.log')
    since = Time.now.utc - (monotonic - converged_at)
    loop do
      runs = File.exist?(log) ? File.readlines(log).map(&:split) : []
      twice = runs.group_by(&:first).select { |_, r| r.size > 1 }
      flunk "round #{number}: cron slots run more than once: #{twice.first(5).map { |slot, r| "#{slot} on #{r.map { |x| x[1] }.join(', ')}" }.join('; ')} (#{@dir})" if twice.any?
      latest = runs.map { |slot, *| Time.parse(slot) }.max
      if latest && latest >= since - 60 # (the slot of the minute it converged in, or later)
        event("round #{number}: cron: #{runs.size} slot(s) run so far, each once; the latest #{latest.strftime('%T')} on #{runs.max_by(&:first)[1]}")
        count('cron slots run', runs.size - (@cron_runs || 0))
        @cron_runs = runs.size
        return
      end
      flunk "round #{number}: no cron slot run #{CRON_BACK}s after converging (the latest: #{latest || 'none'}) (#{@dir})" if monotonic - converged_at > CRON_BACK
      sleep 5
    end
  end

  # node name's app log: [ok: {id => [seq, primary, at]}, unsure ids, refused count]
  def increment_log
    ok = {}
    unsure = Set.new
    refused = 0
    Dir[File.join(@dir, 'primary-*.log')].each do |file|
      File.foreach(file) do |line|
        kind, *rest = line.split
        case kind
        when 'ok' then ok[rest[0]] = [ rest[1].to_i, rest[2], Time.parse(rest[3]) ]
        when 'unsure' then unsure << rest[0]
        when 'refused' then refused += 1
        end
      end
    end
    [ ok, unsure, refused ]
  end

  # on_primary (replication-routing.md §5): every acknowledged block's row on
  # every node, but those a lost database alone had; no number taken twice
  # within one term of one primary (across a switch it may be, counted).
  def increments_check(number)
    ok, unsure, refused = increment_log
    rows = @nodes.map { |node| node.sql.select_rows('SELECT id, seq, primary_node FROM app.soak_increments') }
    held = rows.map { |r| r.to_set(&:first) }
    missing = ok.keys.reject { |id| held.all? { |h| h.include?(id) } }
    # a block on a primary whose database was lost later: gone with it, if it hadn't left yet
    lost, missing = missing.partition { |id| @increments[:replaced].any? { |name, at| name == ok[id][1] && at > ok[id][2] } }
    flunk "round #{number}: on_primary: #{missing.size} acknowledged block(s)' rows missing on some node: #{missing.first(5).map { |id| "#{id} (on #{ok[id][1]} at #{ok[id][2].strftime('%T.%L')})" }.join(', ')} (#{@dir})" if missing.any?
    reused = rows.first.group_by { |_, seq, _| seq }.select { |_, r| r.size > 1 }
    skewed = []
    same_term = reused.filter_map do |seq, r|
      taken = r.filter_map { |id, _, p| [ ok[id].last, p ] if ok[id] }
      next if taken.size < 2
      twice = taken.group_by { |at, _| term_of(at) }.find { |term, in_it| term && in_it.size > 1 } # (two in one term: one is enough)
      next unless twice
      (first, primary), (second, _) = twice[1].sort_by(&:first).first(2)
      # the counter put back on the primary by a late write of the old
      # primary's, stamped by a clock that went wrong during a split: last
      # write wins took the old value (the conflict recorded, its clock note
      # saying so), the primary went on from it. The old primary's last
      # writes, missed at the switch (counted across a switch), arriving
      # later (routing §1; design §5.4). A clock wrong before the split is
      # followed (the floor, design §5.1): no rollback (5 minutes' skew put
      # one back before it)
      if rolled_back_by_skew?(primary, first, second)
        skewed << seq
        next
      end
      "#{seq} (#{r.map { |_, _, p| p }.uniq.join(', ')}, #{r.size} times; in one term at #{first.strftime('%T.%L')} and #{second.strftime('%T.%L')})"
    end
    flunk "round #{number}: on_primary: a number taken twice under one primary, in one term: #{same_term.first(5).join('; ')} (#{@dir})" if same_term.any?
    count('on_primary numbers taken again after a late write under skewed clocks', skewed.size - (@increments[:skewed] || 0)) if skewed.size > (@increments[:skewed] || 0)
    @increments[:skewed] = skewed.size
    count('on_primary blocks', ok.size - @increments[:checked])
    @increments[:checked] = ok.size
    count('on_primary numbers taken again across a switch', reused.size - (@increments[:reused] || 0)) if reused.size > (@increments[:reused] || 0)
    @increments[:reused] = reused.size
    event("round #{number}: on_primary: #{ok.size} block(s) acknowledged, every row on every node; #{unsure.size} unsure, #{refused} refused (no primary in time), " \
          "#{lost.size} lost with a database; #{reused.size} number(s) taken again across a switch" \
          "#{", #{skewed.size} of them within a term, the counter put back by the old primary's late write under a clock minutes ahead" if skewed.any?}")
  end

  # whether the primary's database recorded the counter overwritten by
  # another node's write between the two moments, with the clock note (the
  # nodes' clocks found apart): the only way a primary's own number goes back
  def rolled_back_by_skew?(primary, from, to)
    node = @nodes.find { |n| n.name == primary } or return false
    node.sql.select_value(<<~SQL).to_i.positive?
      SELECT count(*) FROM admin.vs_conflicts
      WHERE tbl = 'app.soak_counters' AND record_id = '#{COUNTER}' AND kind = 'overwritten' AND clock_note IS NOT NULL
        AND created_at > '#{from.utc.iso8601(6)}' AND created_at <= '#{to.utc.iso8601(6)}'
    SQL
  end

  # ---- metrics: a line a minute in metrics.jsonl, per node (a slow leak or
  # a growing log shows over hours) ----

  # a sample a minute; every 5 in runs over 10 hours (each counts every
  # node's log, millions of rows by then)
  METRICS_EVERY = ENV['SOAK'].to_f > 600 ? 300 : 60

  def metrics_loop
    File.open(File.join(@dir, 'metrics.jsonl'), 'a') do |f|
      f.sync = true
      loop do
        begin
          nodes = @nodes.dup.to_h { |node| [ node.name, metrics_of(node) ] }
          nodes.each { |name, m| @sizes[name] = [ m['parents'], m['children'] ] if m['parents'] }
          f.puts(JSON.generate(at: Time.now.utc.iso8601, soak: own_metrics, nodes: nodes))
        rescue StandardError => e # (a sample lost, never the metrics: logged, the next in a minute)
          event("metrics: a sample failed: #{e.class}: #{e.message.lines.first&.strip}")
        end
        sleep METRICS_EVERY
      end
    end
  rescue StandardError => e # (the file itself: nothing to write to)
    event("metrics stopped: #{e.class}: #{e.message.lines.first}")
  end

  # the soak's own process: what grows, if it does (found: 9 GB after 12
  # hours): its memory, Ruby's heap and what it allocated outside it, its
  # threads, its open connections and sockets
  def own_metrics
    status = File.read('/proc/self/status')
    gc = GC.stat
    {
      'rss_kb' => status[/VmRSS:\s+(\d+)/, 1].to_i, 'swap_kb' => status[/VmSwap:\s+(\d+)/, 1].to_i,
      'heap_live_slots' => gc[:heap_live_slots], 'heap_pages' => gc[:heap_allocated_pages], 'malloc_increase_bytes' => gc[:malloc_increase_bytes],
      'oldmalloc_increase_bytes' => gc[:oldmalloc_increase_bytes], 'major_gcs' => gc[:major_gc_count],
      'threads' => Thread.list.size, 'pg_connections' => ObjectSpace.each_object(PG::Connection).count { |c| !c.finished? },
      'sockets' => ObjectSpace.each_object(BasicSocket).count { |s| !s.closed? }, 'fds' => (Dir.children('/proc/self/fd').size rescue nil),
      'ledger' => @ledger_lock.synchronize { @ledger[:inserted].size + @ledger[:deleted].size }
    }
  end

  def metrics_of(node)
    pid = @replicators[node.name]
    rss = (File.read("/proc/#{pid}/status")[/VmRSS:\s+(\d+)/, 1].to_i rescue nil)
    conn = R::Sql.connect("#{node.conninfo} connect_timeout=5")
    # the large tables by the planner's estimate (reltuples, kept by
    # autovacuum): counted, every node's log and data were read in full
    # every 5 minutes, millions of rows by the end, pushing what the
    # replicators use out of memory (the 5-day run's rounds slowed as they
    # grew); the small ones (held, staging, conflicts) counted
    estimate = ->(table) { "(SELECT greatest(reltuples, 0)::bigint FROM pg_class WHERE oid = '#{table}'::regclass)" }
    row = conn.select_rows(<<~SQL).first
      SELECT #{estimate.('admin.vs_transactions')}, #{estimate.('admin.vs_changes')},
             (SELECT count(*) FROM admin.vs_held), (SELECT count(*) FROM admin.vs_staging),
             (SELECT count(*) FROM admin.vs_conflicts), #{estimate.('admin.vs_tombstones')},
             #{estimate.('app.parents')}, #{estimate.('app.children')}, pg_database_size(current_database()),
             (SELECT count(*) FROM pg_stat_activity WHERE datname = current_database())
    SQL
    %w[transactions changes held staging conflicts tombstones parents children db_bytes connections].zip(row.map(&:to_i)).to_h
      .merge('replicator_rss_kb' => rss, 'offline' => @offline[node.name])
  rescue PG::Error => e
    { 'error' => e.message.lines.first.to_s.strip, 'offline' => @offline[node.name] }
  ensure
    conn&.close rescue nil
  end

  # ---- the ledger ----

  # ids (of parents) among those given that the node holds
  def holding(conn, ids)
    ids.each_slice(5000).flat_map do |slice|
      conn.select_values("SELECT id FROM app.parents WHERE id = ANY('{#{slice.join(',')}}'::uuid[])")
    end
  end

  # ids (of parents) among those given whose delete the node holds: a
  # tombstone (never pruned within a soak)
  def tombstoned(conn, ids)
    ids.each_slice(5000).flat_map do |slice|
      conn.select_values("SELECT t.id FROM admin.vs_tombstones t JOIN admin.vs_tables tb ON tb.num = t.tbl " \
                         "WHERE tb.name = 'app.parents' AND t.id = ANY('{#{slice.join(',')}}'::uuid[])")
    end
  end

  # node's database is about to be lost: what it alone had goes with it
  # (whichever node's write it was: it may have been relayed only to this
  # one). An insert on no other node is lost; a delete on no other node (no
  # tombstone on any) is undone. Not "the row still on each": a row of a
  # transaction still on its way (one in parts) is on none yet, its delete
  # neither, and arrives later without it (found by the soak test). A node
  # out of reach could hold either: unsure.
  def ledger_loss(node)
    inserted, deleted = @ledger_lock.synchronize do
      ledger_open
    end
    found = Set.new
    kept = Set.new
    reached = 0
    (@nodes - [ node ]).each do |other|
      conn = R::Sql.connect("#{other.conninfo} connect_timeout=5")
      found.merge(holding(conn, inserted))
      kept.merge(tombstoned(conn, deleted))
      reached += 1
    rescue PG::Error
      nil
    ensure
      conn&.close
    end
    everyone = reached == @nodes.size - 1
    missing = inserted.reject { |id| found.include?(id) }
    undone = deleted.reject { |id| kept.include?(id) }
    @ledger_lock.synchronize { (everyone ? @ledger[:lost] : @ledger[:unsure]).merge((missing + undone).map { |id| pack(id) }) }
    event("LONG: #{node.name}'s loss (ledger): #{missing.size} insert(s) and #{undone.size} delete(s) on no other node: " \
          "#{everyone ? 'lost with it' : "unsure (#{@nodes.size - 1 - reached} node(s) out of reach)"}")
    count('ledger: writes lost with a database', missing.size + undone.size) if everyone
  end

  # a delete whose connection drops before its reply (its server crashed, or
  # every connection terminated, a moment after the commit, or before it)
  # may or may not have happened: its rows unsure, never counted as kept
  # (found: d's delete committed 24 ms before its server's crash; the writer
  # reconnected, the ledger still held the row as kept, and the check
  # flunked a row every node had rightly deleted)
  def in_doubt(ids)
    yield
  rescue PG::ConnectionBad, PG::UnableToSend, PG::AdminShutdown, PG::CrashShutdown
    @ledger_lock.synchronize { @ledger[:unsure].merge(ids.map { |id| pack(id) }) }
    count('ledger: deletes in doubt', ids.size)
    raise
  end

  # the ledger's inserts not deleted and its deletes, neither set aside
  # (unpacked: as the queries want them; under @ledger_lock)
  def ledger_open
    aside = @ledger[:lost] | @ledger[:unsure]
    [ @ledger[:inserted].each_key.filter_map { |id| unpack(id) unless @ledger[:deleted].key?(id) || aside.include?(id) },
      @ledger[:deleted].each_key.filter_map { |id| unpack(id) unless aside.include?(id) } ]
  end

  def pack(id) = [ id.delete('-') ].pack('H*')

  def unpack(bytes)
    h = bytes.unpack1('H*')
    "#{h[0, 8]}-#{h[8, 4]}-#{h[12, 4]}-#{h[16, 4]}-#{h[20, 12]}"
  end

  # after a round: every insert in the ledger that wasn't deleted is on every
  # node; every delete holds everywhere
  def ledger_check(number)
    kept, gone = @ledger_lock.synchronize do
      ledger_open
    end
    @nodes.each do |node|
      missing = kept - holding(node.sql, kept)
      back = holding(node.sql, gone)
      next if missing.empty? && back.empty?
      diagnose(convergence)
      flunk "round #{number}: the ledger: #{node.name} lacks #{missing.size} acknowledged insert(s) (#{missing.first(3).join(', ')}) " \
            "and holds #{back.size} deleted row(s) (#{back.first(3).join(', ')}) (#{@dir})"
    end
    event("round #{number}: ledger: #{kept.size} inserts on every node, #{gone.size} deletes held; #{@ledger[:lost].size} lost with a database, #{@ledger[:unsure].size} unsure")
    # the tombstones left, and those dropped so far (pruning within the run, or after the keep in a long one)
    counts = @nodes.map { |node| "#{node.name} #{node.sql.select_value('SELECT count(*) FROM admin.vs_tombstones')}" }
    dropped = Dir[File.join(@dir, 'replicator-*.log')].sum { |f| File.foreach(f).sum { |l| l[/dropped (\d+) tombstone/, 1].to_i } }
    event("round #{number}: tombstones #{counts.join(', ')}; #{dropped} dropped so far (keep #{KEEP}s)")
  end

  # every node holding every other's latest transaction; nothing held or part-way
  def convergence
    heads = @nodes.to_h { |n| [ n.origin, n.value("SELECT coalesce(max(seq), 0) FROM admin.vs_transactions WHERE origin = #{n.origin}").to_i ] }
    behind = @nodes.flat_map do |n|
      (@nodes - [ n ]).filter_map do |o|
        at = n.value("SELECT coalesce((SELECT seq FROM admin.vs_positions WHERE origin = #{o.origin}), 0)").to_i
        "#{n.name} lacks #{heads[o.origin] - at} of #{o.name}" if at < heads[o.origin]
      end
    end
    held = @nodes.sum { |n| n.value('SELECT count(*) FROM admin.vs_held').to_i }
    staging = @nodes.sum { |n| n.value('SELECT count(*) FROM admin.vs_staging').to_i }
    { converged: behind.empty? && held.zero? && staging.zero?, heads: heads, behind: behind, held: held, staging: staging }
  end

  # how many transactions the nodes lack between them (convergence's behind)
  def lacking(state) = state[:behind].sum { |line| line[/lacks (\d+)/, 1].to_i }

  def state_counts
    rows = @nodes.first.value('SELECT count(*) FROM app.parents')
    conflicts = @nodes.sum { |n| n.value('SELECT count(*) FROM admin.vs_conflicts').to_i }
    "#{rows} parents, #{conflicts} conflicts recorded"
  end

  def diagnose(state)
    @replicators.each_value { |pid| Process.kill('USR1', pid) rescue nil }
    sleep 2
    File.open(File.join(@dir, 'diagnosis.txt'), 'a') do |f|
      f.puts("== #{Time.now}: #{state.inspect}")
      (@servers ? @nodes : @nodes.first(1)).each do |node| # (one server, or each node's)
        with_admin(node) do |admin|
          admin.select_rows(<<~SQL).each { |r| f.puts("   activity #{r.join(' | ')}") }
            SELECT datname, pid, usename, state, wait_event_type, wait_event, now() - xact_start, left(query, 160)
            FROM pg_stat_activity WHERE datname LIKE '#{H::PREFIX}%' AND pid <> pg_backend_pid() ORDER BY datname, xact_start
          SQL
          admin.select_rows(<<~SQL).each { |r| f.puts("   lock wait #{r.join(' | ')}") }
            SELECT a.datname, a.pid, pg_blocking_pids(a.pid)::text, left(a.query, 120) FROM pg_stat_activity a
            WHERE a.datname LIKE '#{H::PREFIX}%' AND cardinality(pg_blocking_pids(a.pid)) > 0
          SQL
        end
      rescue PG::Error => e
        f.puts("   #{node.name}'s server: #{e.message.lines.first}")
      end
      @nodes.each do |n|
        f.puts("-- #{n.name}: positions #{n.value('SELECT admin.vs_positions_json()')}")
        n.rows('SELECT origin, seq, tbl, id, op, reason FROM admin.vs_held LIMIT 20').each { |r| f.puts("   held #{r.join(' ')}") }
        n.rows('SELECT origin, seq, received FROM admin.vs_staging').each { |r| f.puts("   staging #{r.join(' ')}") }
        f.puts(File.readlines(File.join(@dir, "replicator-#{n.name}.log")).last(120).join) if File.exist?(File.join(@dir, "replicator-#{n.name}.log"))
      end
    end
  end
end
