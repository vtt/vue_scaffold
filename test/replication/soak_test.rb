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
# column added node by node (a rolling deploy), a 12,000-row transaction.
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
    @forks = ForkServer.new # (the replicators' parent: made while this process is still small)
    if ENV['SOAK_CLUSTERS'].present?
      skip 'SOAK_CLUSTERS: no PostgreSQL server binaries (initdb) under /usr/lib/postgresql' unless SoakClusters.available?
      @servers = %w[a b c].to_h { |name| [ name, SoakClusters.create(File.join(@dir, 'clusters'), name) ] }
      @server_lock = Mutex.new
    end
    @nodes = H.build(3, servers: @servers&.transform_values { |srv| on(srv) })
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
    @nodes.each { |node| start_replicator(node) }
    @counts = Hash.new(0)
    @counts_lock = Mutex.new
    @columns = [] # added by the rolling deploys so far (each on every node by the end of its round)
    @deployed = Hash.new { |h, k| h[k] = [] } # node name => the columns its deploys added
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
        exit!(1)
      end
    end
    event("seed #{@seed}; profile #{profile}; databases #{@nodes.map(&:db).join(', ')}; logs #{@dir}; MALLOC_ARENA_MAX #{ENV['MALLOC_ARENA_MAX'] || 'unset'}")
    @metrics = Thread.new { metrics_loop }
  end

  teardown do
    @metrics&.kill
    next unless @nodes
    @replicators&.each_value { |pid| Process.kill('KILL', pid) rescue nil }
    @replicators&.each_value { |pid| ForkServer.stop(pid) }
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
    @replicators[node.name] = @forks.start(:replicator, node.name, node.conninfo, ports, ix(node), @dir)
  end

  # a replicator, in a child of the fork server (see fork_server.rb)
  ForkServer.job(:replicator) do |name, conninfo, ports, me, dir|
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
      replicator = R::Replicator.new(conninfo, logger: Logger.new(log), poll: 2, keep_seconds: KEEP)
      Signal.trap('TERM') { replicator.stop }
      replicator.run
    rescue Exception => e # rubocop:disable Lint/RescueException
      File.write(log, "#{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}\n", mode: 'a')
      # a replicator never ends on its own (kill -9 can't be rescued; TERM
      # is a stop): the round fails at once, saying so
      File.write(File.join(dir, 'replicator-exits.log'), "#{Time.now.strftime('%T.%L')} #{name}: #{e.class}: #{e.message.lines.first&.strip}\n", mode: 'a')
    end
  end

  # the logs kept this long: the least the gem allows (3 days, as production
  # would): nothing is pruned within a soak (pruning: lifecycle_test)
  KEEP = VueScaffold::Replication::MIN_KEEP

  # whether the node's replicator should be running (stopped: its server
  # down, its database being replaced, d not joined yet or removed; d
  # leaving keeps it, to deliver what it wrote)
  def replicating?(node) = !%i[down replacing joining gone].include?(@offline[node.name])

  def replicator_alive?(node) = ForkServer.alive?(@replicators[node.name])

  # ---- a round: load on every node, faults among them ----

  def run_round(seconds)
    @stop = false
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
              col = @columns.sample(random: random)
              # (a new column written once attached here, as an app's new code runs after its migrations)
              attached = col && conn.select_value("SELECT admin.vs_attnums((SELECT num FROM admin.vs_tables WHERE name = 'app.parents')) ? '#{col}'") == 't'
              attached ? "#{col} = #{q["v#{random.rand(99)}"]}" : "tags = '[#{random.rand(9)}]'"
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
      # (at most COLUMNS a run: every one stays, so the table widens for good;
      # the 5-day run's 556 by its third day made every applied change cost
      # ever more, a column map and an UPDATE as wide, the rounds slowing as
      # it grew, and PostgreSQL's 1,600 (dropped ones counted) was near)
      return if @columns.size >= COLUMNS
      column, order = @deploy_lock.synchronize do
        c = "extra_#{@columns.size + 1}"
        @columns << c
        [ c, @nodes.shuffle(random: @random) ]
      end
      gaps = order.map { @random.rand(5.0..40.0) }
      event("rolling deploy: #{column} added on #{order.map(&:name).join(', ')}, #{gaps.map(&:round).join('s, ')}s apart")
      count('rolling deploys')
      thread = Thread.new do
        order.zip(gaps).each do |n, gap|
          migrate(n, column)
          sleep gap
        end
      end
      thread[:migration] = true
      @pending << thread
    end
  end

  COLUMNS = 40 # the rolling deploys' columns, at most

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
    ForkServer.stop(@replicators[node.name])
    @write_locks[node.name].synchronize { ledger_loss(node) } # (its replicator gone: nothing more leaves it)
    copy_and_join(node, seed)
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
      (@deployed[node.name] - columns_of(node)).each { |column| migrate(node, column, rebuild: true) }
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
        (@deployed[node.name] - columns_of(node)).tap { |m| @offline.delete(node.name) if m.empty? }
      end
      break if missing.empty?
      missing.each { |column| migrate(node, column, rebuild: true) }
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
    # its deploy: every column deployed anywhere so far; a deploy starting
    # from now on finds it among the nodes (and leaves the column to its join)
    @deploy_lock.synchronize do
      @deployed['d'] = @columns.dup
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

  # each node runs its own migration, capture off, then the column attached (§13)
  # (a connection of its own each time, tried again: a fault may end any
  # connection, and node.sql was once ended mid-rejoin, failing the soak)
  def columns_of(node)
    conn = R::Sql.connect(node.conninfo)
    conn.select_values("SELECT attname FROM pg_attribute WHERE attrelid = 'app.parents'::regclass AND attnum > 0 AND NOT attisdropped")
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
  def migrate(node, column, rebuild: false)
    unless rebuild
      sleep 1 while @offline[node.name] == :down
      left = @deploy_lock.synchronize { (@deployed[node.name] |= [ column ]) if %i[replacing joining].include?(@offline[node.name]) }
      return event("#{node.name}: #{column} left to its (re)join (its database being made)") if left
      return event("#{node.name}: #{column} not deployed (it's leaving)") if %i[leaving gone].include?(@offline[node.name])
    end
    conn = R::Sql.connect(node.conninfo)
    conn.execute("SET vs.capture = 'off'")
    conn.execute("ALTER TABLE app.parents ADD COLUMN IF NOT EXISTS #{column} text")
    R.attach_all!(conn, schemas: %w[app], local_columns: LOCAL_COLUMNS)
    @deploy_lock.synchronize { @deployed[node.name] |= [ column ] }
    event("#{node.name}: #{column} added")
  rescue PG::Error => e
    event("#{node.name}: migrating #{column} failed: #{e.message.lines.first&.strip}; retried")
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
    @offline.clear
    @nodes.each { |node| start_server(node) }
    @links.each_value(&:reset!)
    @nodes.each { |node| start_replicator(node) unless replicator_alive?(node) }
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
    alerts = R::Alerts.current(node.sql)
    skew = ENV['SOAK_SKEW'].to_i
    return alerts if skew.zero?
    alerts = alerts.reject { |key, _| key.start_with?('clock_split:') }
    key = skew >= R::Clock::FAULT_MS ? 'clock_fault' : 'clock' if skew >= R::Clock::ALERT_MS
    return alerts if key.nil? || %w[b d].include?(node.name)
    return alerts.merge('missing' => "no #{key} alert for #{node.name}'s clock, #{skew} ms off") unless alerts.key?(key)
    alerts.except(key)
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
