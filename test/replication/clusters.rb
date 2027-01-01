# Private PostgreSQL servers for the soak test (SOAK_CLUSTERS=1, §17): one per
# node, made with initdb under tmp/soak-clusters, reached over TCP on
# 127.0.0.1 only (trust: the soak's own user). A node's server can then crash
# (an immediate stop: WAL recovery at the next start) and restart on its own,
# as a real one does, without touching the other nodes or the test server;
# and each has its own system identifier, as real nodes do.
require 'socket'
require 'fileutils'

module SoakClusters
  # the version pg_dump and pg_restore on the PATH are (copies are made with
  # those), or SOAK_PG_VERSION
  VERSION = (ENV['SOAK_PG_VERSION'].presence || `pg_dump --version`[/\s(\d+)\./, 1]).to_s
  BIN = ["/usr/lib/postgresql/#{VERSION}/bin"].find { |d| File.executable?(File.join(d, 'initdb')) }

  Server = Struct.new(:name, :root, :port, keyword_init: true) do
    def data = File.join(root, 'data')
    def log = File.join(root, 'server.log')
    def conninfo(db) = "host=127.0.0.1 port=#{port} dbname=#{db}"
    def socket = TCPSocket.new('127.0.0.1', port)

    # pg_isready: 0 accepting connections, 1 rejecting them (starting up: a
    # crash's WAL replayed first), 2 no answer
    def ready_state = system(File.join(BIN, 'pg_isready'), '-q', '-h', '127.0.0.1', '-p', port.to_s) ? 0 : $?.exitstatus

    # accepting connections (an open port isn't: a server replaying WAL listens,
    # and refuses each connection until it's done)
    def up? = ready_state.zero?
  end

  module_function

  def available? = !BIN.nil?

  # A new server, started: its data under root/name (anything there before
  # is removed), a free port.
  def create(root, name)
    raise "no PostgreSQL #{VERSION} server binaries (initdb) under /usr/lib/postgresql" unless available?
    dir = File.join(root, name)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    server = Server.new(name: name, root: dir, port: free_port)
    system(File.join(BIN, 'initdb'), '-D', server.data, '-A', 'trust', '-E', 'UTF8', '--locale=C.UTF-8', '--no-instructions',
           out: File::NULL, err: File.join(dir, 'initdb.log'), exception: true)
    File.open(File.join(server.data, 'postgresql.conf'), 'a') do |f|
      f.puts <<~CONF
        # the soak's
        listen_addresses = '127.0.0.1'
        port = #{server.port}
        unix_socket_directories = ''
        max_connections = 200
        shared_buffers = '1GB'        # (128MB, the default: by the end of a long run every node's
        effective_cache_size = '4GB'  #   tables outgrew it, and the rounds slowed as they grew)
        max_wal_size = '4GB'          # (1GB: checkpoints forced under load)
        fsync = on                    # crashes are real: what's committed must survive them
        synchronous_commit = on
        log_min_messages = warning
        log_line_prefix = '%m [%p] %d '
      CONF
    end
    start(server)
    server
  end

  # Started, and waited for as long as it's starting. A start after a crash
  # replays the WAL first, as long as that takes: found by the soak, on a
  # loaded machine over 7 minutes, past pg_ctl's wait. The start's retry then
  # found the port open and went on to a server still refusing connections.
  def start(server)
    system(File.join(BIN, 'pg_ctl'), '-D', server.data, '-l', server.log, '-w', '-t', '300', 'start', out: File::NULL) unless server.ready_state == 1
    sleep 5 while (state = server.ready_state) == 1
    raise "#{server.data}: not started (pg_isready #{state}; #{server.log})" unless state.zero?
  end

  # A crash: every process stopped at once, nothing flushed but what was
  # committed (WAL); the next start recovers.
  def crash(server)
    system(File.join(BIN, 'pg_ctl'), '-D', server.data, '-m', 'immediate', '-w', 'stop', out: File::NULL, err: File::NULL)
  end

  def stop(server)
    system(File.join(BIN, 'pg_ctl'), '-D', server.data, '-m', 'fast', '-w', '-t', '120', 'stop', out: File::NULL, err: File::NULL)
  end

  # Stopped and its data removed (a soak that passed).
  def destroy(server)
    stop(server)
    FileUtils.rm_rf(server.root)
  end

  def free_port
    probe = TCPServer.new('127.0.0.1', 0)
    probe.addr[1]
  ensure
    probe&.close
  end
end
