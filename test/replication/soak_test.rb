require 'test_helper'
require 'socket'
require_relative 'harness'

# The soak test (§17): three nodes with real replicator processes, an app-like
# write load on each, and faults injected for as long as asked; every round,
# the faults healed, the nodes left to converge, and every pair compared (the
# consistency check, and every row and version). Not part of the suite:
#
#   SOAK=30 bin/test test/replication/soak_test.rb       # 30 minutes
#   SOAK=30 SOAK_ROUND=5 SOAK_SEED=1234 ...              # rounds of 5 minutes, a seed
#   SOAK=480 SOAK_ROUND=60 SOAK_PROFILE=extended ...     # long outages too (below)
#   VS_REP_PREFIX=vs_soak ...                            # databases of its own (beside the suite)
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
# copy of a live node's taken under load (pg_dump), the node rejoining.
# Logs, events and, on a failure, the databases (kept) under tmp/soak/.
class ReplicationSoakTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  LOCAL_COLUMNS = { 'app.parents' => %w[child_count] }.freeze
  CONVERGE = 600 # seconds for the healed nodes to converge

  # A TCP proxy: one node's replicator (and claims) to another's PostgreSQL.
  class Link
    attr_reader :port, :name

    def initialize(name, target)
      @name = name
      @target = target
      @server = TCPServer.new('127.0.0.1', 0)
      @port = @server.addr[1]
      @holds = Hash.new(0)
      @mode = :up
      @pairs = []
      @lock = Mutex.new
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

    def accept_loop
      loop do
        client = @server.accept
        if mode == :cut
          client.close
          next
        end
        upstream = begin
          @target.call
        rescue SystemCallError
          client.close
          next
        end
        pair = [ client, upstream ]
        @lock.synchronize { @pairs << pair }
        Thread.new { pump(client, upstream, pair) }
        Thread.new { pump(upstream, client, pair) }
      end
    rescue IOError, SystemCallError
      nil # closed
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
    @nodes = H.build(3)
    @socket_dir = H.admin.select_value('SHOW unix_socket_directories').split(',').first.strip # (once: the links' threads share nothing)
    @links = {}
    @nodes.each do |from|
      @nodes.each do |to|
        next if from.equal?(to)
        @links[[ ix(from), ix(to) ]] = Link.new("#{from.name}->#{to.name}", method(:pg_socket))
      end
    end
    # every node knows each peer by a placeholder port, 9<its index> (an
    # origin changes when a node rejoins; the index doesn't): each
    # replicator turns it into its own link to that peer
    @nodes.each do |node|
      @nodes.each { |other| R::Node.add_peer!(node.sql, origin: other.origin, node: other.name, conninfo: peer_info(other)) }
    end
    H.sync(@nodes)
    @replicators = {}
    @nodes.each { |node| start_replicator(node) }
    @counts = Hash.new(0)
    @counts_lock = Mutex.new
    @columns = [] # added by the rolling deploys so far (each on every node by the end of its round)
    @deployed = Hash.new { |h, k| h[k] = [] } # node name => the columns its deploys added
    @offline = {} # node name => :down (its server off) or :replacing (its database lost, rejoining)
    @deploy_lock = Mutex.new
    @parent = Process.pid
    Signal.trap('USR1') { dump_threads('USR1') } # (a diagnosis: where the soak's own threads are)
    %w[TERM INT HUP].each do |signal|
      Signal.trap(signal) do
        @events.puts("#{Time.now.strftime('%H:%M:%S.%L')} signal #{signal}") rescue nil
        @replicators&.each_value { |pid| Process.kill('KILL', pid) rescue nil }
        exit!(1)
      end
    end
    event("seed #{@seed}; profile #{profile}; databases #{@nodes.map(&:db).join(', ')}; logs #{@dir}")
  end

  teardown do
    next unless @nodes
    @replicators&.each_value { |pid| Process.kill('KILL', pid) rescue nil }
    @replicators&.each_value { |pid| Process.wait(pid) rescue nil }
    @links&.each_value(&:close)
    if passed?
      H.teardown(@nodes)
    else
      @nodes.each { |node| node.sql.close rescue nil }
      event("FAILED: databases kept (#{@nodes.map(&:db).join(', ')}); logs in #{@dir}")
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

  # the test server's PostgreSQL, as its own connections reach it (socket or TCP)
  def pg_socket
    host, port = H.server[:host], (H.server[:port] || 5432).to_i
    if host && !host.start_with?('/')
      TCPSocket.new(host, port)
    else
      dir = host || @socket_dir
      UNIXSocket.new(File.join(dir, ".s.PGSQL.#{port}"))
    end
  end

  def peer_info(node)
    H.server.merge(host: '127.0.0.1', port: "9#{ix(node)}", dbname: node.db).map { |k, v| "#{k}=#{v}" }.join(' ')
  end

  # a node's link to a peer, as a conninfo (for claims)
  def link_info(from, to) = peer_info(to).sub("port=9#{ix(to)}", "port=#{@links[[ ix(from), ix(to) ]].port}")

  def ix(node) = %w[a b c].index(node.name) + 1

  def start_replicator(node)
    if (old = @replicators[node.name]) # (never two: a restart scheduled twice)
      Process.kill('KILL', old) rescue nil
      Process.wait(old) rescue nil
    end
    ports = @links.to_h { |(from, to), link| [ [ from, to ], link.port ] }
    log = File.join(@dir, "replicator-#{node.name}.log")
    parent = Process.pid
    @replicators[node.name] = fork do
      begin
        # the proxies' sockets, inherited: a copy left open here keeps a
        # connection the soak's proxy closed (a cut) open, with no FIN; its
        # client then waits for ever (found: a writer stuck for good)
        ObjectSpace.each_object(BasicSocket) { |s| s.close rescue nil }
        Thread.new { loop { exit!(0) if Process.ppid != parent; sleep 1 } } # (the soak gone: so is this)
        Signal.trap('USR1') do # (a diagnosis: where every thread is)
          File.open(log, 'a') { |f| Thread.list.each { |t| f.puts("-- thread #{t.inspect}\n#{t.backtrace&.first(12)&.join("\n")}") } }
        end
        me = ix(node)
        R::Sql.singleton_class.prepend(Module.new do
          define_method(:connect) { |info| super(info.gsub(/port=9(\d+)/) { "port=#{ports.fetch([ me, Regexp.last_match(1).to_i ])}" }) }
        end)
        replicator = R::Replicator.new(node.conninfo, logger: Logger.new(log), poll: 2, keep_seconds: KEEP)
        Signal.trap('TERM') { replicator.stop }
        replicator.run
      rescue Exception => e # rubocop:disable Lint/RescueException
        File.write(log, "#{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}\n", mode: 'a')
      ensure
        exit!(0)
      end
    end
  end

  # the logs kept this long: the least the gem allows (3 days, as production
  # would): nothing is pruned within a soak (pruning: lifecycle_test)
  KEEP = VueScaffold::Replication::MIN_KEEP

  def replicator_alive?(node)
    pid = @replicators[node.name] or return false
    Process.waitpid(pid, Process::WNOHANG).nil?
  rescue Errno::ECHILD
    false
  end

  # ---- a round: load on every node, faults among them ----

  def run_round(seconds)
    @stop = false
    threads = @nodes.map { |node| Thread.new { write_loop(node) } }
    faults = Thread.new { fault_loop }
    long = profile == 'extended' ? Thread.new { long_loop } : nil
    @stopped_at = nil
    sleep seconds
    @stopped_at = monotonic
    @stop = true
    # every thread ends within minutes of the stop (a fault's span, a rolling
    # deploy, a rejoin): one that doesn't is stuck, and the soak says where
    # instead of hanging
    finish = monotonic + JOIN_LIMIT
    ([ faults, long ] + threads + (@pending || [])).compact.each do |t|
      next if t.join([ finish - monotonic, 0 ].max)
      dump_threads('stuck')
      flunk "the soak's own threads didn't end within #{JOIN_LIMIT}s of the round's end (stuck: #{t.inspect}); threads in #{@dir}/threads.txt"
    end
    @pending = []
  end

  JOIN_LIMIT = 900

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
      if @offline[node.name]
        sleep 1
        next
      end
      begin
        conn ||= R::Sql.connect(node.conninfo)
        write(node, conn, random)
        count('writes')
      rescue PG::ConnectionBad, PG::UnableToSend, PG::AdminShutdown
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

  def write(node, conn, random)
    q = ->(v) { conn.quote(v) }
    case random.rand(100)
    when 0...25
      a = random.rand(100)
      conn.execute("INSERT INTO app.parents (name, n, tags, prefs, starts_on, ends_on, body) VALUES (#{q["p#{random.rand(1_000_000)}"]}, #{random.rand(1000)}, " \
                   "'[#{random.rand(9)}]', '{\"k#{random.rand(5)}\": #{random.rand(9)}}', #{a}, #{a + random.rand(50)}, #{random.rand(10).zero? ? "repeat('x', 3000)" : 'NULL'})")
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
      conn.execute("DELETE FROM app.parents WHERE id = '#{id}'")
    when 60...78
      id = pick(conn, 'app.parents') or return
      conn.execute("INSERT INTO app.children (parent_id, name) VALUES ('#{id}', #{q["c#{random.rand(1000)}"]})")
    when 78...84
      id = pick(conn, 'app.children') or return
      conn.execute("DELETE FROM app.children WHERE id = '#{id}'")
    when 84...86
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
    peers = (@nodes - [ node ]).filter_map do |other|
      [ other.origin, R::Sql.connect("#{link_info(node, other)} connect_timeout=2") ]
    rescue PG::Error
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
      pid = @replicators[node.name]
      Process.kill('KILL', pid) rescue nil
      Process.wait(pid) rescue nil
      down = @random.rand(1.0..15.0)
      event("kill -9 #{node.name}'s replicator; back in #{down.round}s")
      count('replicators killed')
      later(down) { start_replicator(node) unless @offline[node.name] }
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
      event("every connection to #{node.name}'s database terminated (a database restart)")
      count('databases restarted')
      H.admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{node.db}' AND pid <> pg_backend_pid()")
    when 88...94
      event("#{node.name}: a 12,000-row transaction (delivered in parts)")
      count('large transactions')
      @pending << Thread.new do
        conn = R::Sql.connect(node.conninfo)
        conn.execute("INSERT INTO app.parents (name, n) SELECT 'large ' || g, g FROM generate_series(1, 12000) g")
      rescue PG::Error => e
        event("large transaction on #{node.name}: #{e.message.lines.first&.strip}")
      ensure
        conn&.close
      end
    else
      return if @pending.any? { |t| t[:migration] && t.alive? }
      column = "extra_#{@columns.size + 1}"
      @columns << column
      order = @nodes.shuffle(random: @random)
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

  # ---- the extended profile: long outages, one at a time ----

  def long_loop
    forced = ENV['SOAK_LONG']&.to_i # (one scenario only, sooner: trying it out)
    until @stop
      wait(forced ? @random.rand(15.0..45.0) : @random.rand(60.0..300.0)) or break
      node = @nodes.sample(random: @random)
      case forced || @random.rand(6)
      when 0
        span = @random.rand(900.0..2700.0)
        links = @links.select { |(from, to), _| [ from, to ].include?(ix(node)) }.values
        event("LONG: #{node.name} cut off for #{(span / 60).round} min, both sides writing")
        count('long splits')
        hold(span, links, :cut)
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
        Process.kill('KILL', @replicators[node.name]) rescue nil
        Process.wait(@replicators[node.name]) rescue nil
        links = @links.select { |(from, to), _| [ from, to ].include?(ix(node)) }.values
        hold(span, links, :cut)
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
      else
        link = @links.values.sample(random: @random)
        span = @random.rand(600.0..1800.0)
        event("LONG: #{link.name} (one way) cut for #{(span / 60).round} min")
        count('one-way cuts')
        hold(span, [ link ], :cut)
      end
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
    Process.kill('KILL', @replicators[node.name]) rescue nil
    Process.wait(@replicators[node.name]) rescue nil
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
        system('pg_dump', '-Fc', '-f', dump, '-d', seed.db, exception: true, err: File.join(@dir, 'copy.log'))
        node.sql.close rescue nil
        H.admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{node.db}' AND pid <> pg_backend_pid()")
        H.admin.execute("DROP DATABASE IF EXISTS #{node.db}")
        H.admin.execute("CREATE DATABASE #{node.db}")
        system('pg_restore', '--no-owner', '-d', node.db, dump, exception: true, err: File.join(@dir, 'copy.log'))
      rescue RuntimeError => e # (a fault ended the dump's or the restore's connection: copied again)
        raise if @stopped_at && monotonic > @stopped_at + 600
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
        raise if @stopped_at && monotonic > @stopped_at + 600
      rescue R::Refused, PG::Error => e
        raise if @stopped_at && monotonic > @stopped_at + 600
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
    event("LONG: #{node.name} rejoined as origin #{node.origin}")
  rescue StandardError => e
    event("LONG: rejoining #{node.name} failed: #{e.class}: #{e.message.lines.first&.strip}")
    raise
  end

  # links held in a mode for span (or until the round ends)
  def hold(span, links, mode)
    links.each { |l| l.hold(mode) }
    wait(span)
  ensure
    links.each { |l| l.release(mode) }
  end

  def wait(seconds)
    finish = monotonic + seconds
    sleep 1 while monotonic < finish && !@stop
    !@stop
  end

  def later(seconds, &block)
    @pending << Thread.new do
      sleep seconds
      block.call
    end
  end

  # each node runs its own migration, capture off, then the column attached (§13)
  def columns_of(node)
    node.sql.select_values("SELECT attname FROM pg_attribute WHERE attrelid = 'app.parents'::regclass AND attnum > 0 AND NOT attisdropped")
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
      left = @deploy_lock.synchronize { (@deployed[node.name] |= [ column ]) if @offline[node.name] == :replacing }
      return event("#{node.name}: #{column} left to its rejoin (its database being replaced)") if left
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
    until stable >= 3
      state = convergence
      stable = state == last && state[:converged] ? stable + 1 : 0
      last = state
      if monotonic - started > CONVERGE
        diagnose(state)
        flunk "round #{number}: not converged after #{CONVERGE}s: #{state.inspect} (#{@dir})"
      end
      sleep 2
    end
    event("round #{number}: converged in #{(monotonic - started).round}s; #{state_counts}")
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
    count('rounds verified')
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
      H.admin.select_rows(<<~SQL).each { |r| f.puts("   activity #{r.join(' | ')}") }
        SELECT datname, pid, usename, state, wait_event_type, wait_event, now() - xact_start, left(query, 160)
        FROM pg_stat_activity WHERE datname LIKE '#{H::PREFIX}%' AND pid <> pg_backend_pid() ORDER BY datname, xact_start
      SQL
      H.admin.select_rows(<<~SQL).each { |r| f.puts("   lock wait #{r.join(' | ')}") }
        SELECT a.datname, a.pid, pg_blocking_pids(a.pid)::text, left(a.query, 120) FROM pg_stat_activity a
        WHERE a.datname LIKE '#{H::PREFIX}%' AND cardinality(pg_blocking_pids(a.pid)) > 0
      SQL
      @nodes.each do |n|
        f.puts("-- #{n.name}: positions #{n.value('SELECT admin.vs_positions_json()')}")
        n.rows('SELECT origin, seq, tbl, id, op, reason FROM admin.vs_held LIMIT 20').each { |r| f.puts("   held #{r.join(' ')}") }
        n.rows('SELECT origin, seq, received FROM admin.vs_staging').each { |r| f.puts("   staging #{r.join(' ')}") }
        f.puts(File.readlines(File.join(@dir, "replicator-#{n.name}.log")).last(120).join) if File.exist?(File.join(@dir, "replicator-#{n.name}.log"))
      end
    end
  end
end
