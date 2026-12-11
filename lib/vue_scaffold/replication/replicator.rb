# A node's replicator (§7.1): one sender per peer, woken by this node's
# commits (NOTIFY vs_committed) and every 30 s, reconnecting with backoff.
# `bundle exec vs-replicate` runs one; tests drive senders directly.
module VueScaffold
  module Replication
    class Replicator
      POLL = 30
      BACKOFF = [ 1, 2, 5, 10, 30 ].freeze

      attr_reader :errors

      # local_conninfo: this node's database; peers come from vs_nodes (their
      # address), logged in with peer_credentials ("user=vs_peer password=...").
      def initialize(local_conninfo, logger: nil, peer_credentials: nil)
        @local_conninfo = local_conninfo
        @peer_credentials = peer_credentials
        @logger = logger
        @wakes = []
        @stopping = false
        @errors = Queue.new
      end

      def run
        local = Sql.connect(@local_conninfo)
        me = Node.state(local) or raise 'not a node: run vs:replication:init or join first'
        peers = local.select_rows("SELECT origin, node, conninfo FROM #{SCHEMA}.vs_nodes WHERE origin <> #{me[:origin]} AND state = 'active' AND conninfo IS NOT NULL")
        local.close
        @threads = peers.map do |origin, node, conninfo|
          wake = Queue.new
          @wakes << wake
          Thread.new { peer_loop(origin.to_i, node, conninfo, wake) }
        end
        @threads << Thread.new { listen_loop }
        @threads.each(&:join)
      end

      def stop
        @stopping = true
        @wakes.each { |wake| wake << :stop }
      end

      private

      def log(message) = @logger&.info("[vs-replicate] #{message}")

      def listen_loop
        conn = Sql.connect(@local_conninfo)
        conn.execute('LISTEN vs_committed')
        until @stopping
          conn.pg.wait_for_notify(1) # (a second at most, so stop is prompt; senders poll on their own)
          @wakes.each { |wake| wake << :commit if wake.empty? }
        end
      ensure
        conn&.close
      end

      def peer_loop(origin, node, conninfo, wake)
        attempt = 0
        until @stopping
          begin
            local = Sql.connect(@local_conninfo)
            peer = Sql.connect([ conninfo, @peer_credentials ].compact.join(' '))
            sender = Sender.new(local, peer, peer_origin: origin)
            sender.hello!
            log("connected to #{node}")
            attempt = 0
            until @stopping
              sent = sender.deliver!
              log("#{sent} transaction(s) to #{node}") if sent.positive?
              wait(wake, POLL)
            end
          rescue PG::Error, Refused => e
            @errors << e
            log("#{node}: #{e.message.lines.first&.strip}")
            wait(wake, BACKOFF[[ attempt, BACKOFF.size - 1 ].min])
            attempt += 1
          ensure
            local&.close
            peer&.close
          end
        end
      end

      def wait(wake, seconds) = wake.pop(timeout: seconds)
    end
  end
end
