# A node's replicator (§7.1): one sender per peer, woken by this node's
# commits (NOTIFY vs_committed) and every 30 s, reconnecting with backoff.
# Every 30 s it also checks the database is still the one the node was made in
# (§12.3) and looks for new or removed peers (membership replicates, §3.1);
# every 10 minutes it prunes the log (§7.6). Senders measure the peers'
# clocks (§5.3); while a peer is cut off the time service is logged every
# minute, and clocks found apart on reconnecting are recorded (§5.4).
# `bin/rails vue_scaffold:replication:run` runs one; tests drive senders directly.
module VueScaffold
  module Replication
    class Replicator
      POLL = 30
      HELLO_EVERY = 60 # a hello even while delivering, for the peer's clock (§5.3)
      CLOCK_EVERY = 60 # the clock log while a peer is cut off, conflicts of a split marked (§5.4)
      PRUNE_EVERY = 600
      LISTEN_RETRY = 2
      BACKOFF = [ 1, 2, 5, 10, 30 ].freeze

      Peer = Struct.new(:origin, :node, :conninfo, :wake, :thread, :stopping, keyword_init: true)

      attr_reader :errors

      # local_conninfo: this node's database; peers come from vs_nodes (their
      # address), logged in with peer_credentials ("user=vs_peer password=...").
      # on_applied: called (in the main loop) after changes are applied here
      # and every poll: the app's hooks (Hooks.run!).
      def initialize(local_conninfo, logger: nil, peer_credentials: nil, keep_seconds: nil, poll: POLL, on_applied: nil)
        @on_applied = on_applied
        @local_conninfo = local_conninfo
        @peer_credentials = peer_credentials
        Replication.check_keep!(keep_seconds, 'the replicator')
        @keep_seconds = keep_seconds
        @poll = poll
        @logger = logger
        @peers = {}
        @stopping = false
        @errors = Queue.new
        @tick = Queue.new
      end

      def run
        listener = Thread.new { listen_loop }
        last_prune = 0
        last_clock = 0
        until @stopping
          local = Sql.connect(@local_conninfo)
          begin
            raise 'not a node: run vue_scaffold:replication:init or join first' unless Node.state(local)
            state = Node.check!(local)
            log("stopped: #{Node.state(local)[:reason]}") if state == 'stopped' && @reported != state
            @reported = state
            refresh_peers(local)
            run_hooks
            free_claims(local)
            if Process.clock_gettime(Process::CLOCK_MONOTONIC) - last_clock > CLOCK_EVERY
              Clock.log!(local) if Clock.cut_off?(local)
              marked = Clock.mark_conflicts!(local)
              log("#{marked} conflict(s) marked: clocks apart in the split they came from") if marked.positive?
              last_clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            end
            if @keep_seconds && Process.clock_gettime(Process::CLOCK_MONOTONIC) - last_prune > PRUNE_EVERY
              pruned = Node.prune!(local, keep_seconds: @keep_seconds)
              log("pruned #{pruned} transaction(s)") if pruned.positive?
              last_prune = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            end
          rescue PG::Error => e
            @errors << e
            log("local database: #{e.message.lines.first&.strip}")
          ensure
            local.close
          end
          @tick.pop(timeout: @poll)
        end
        @peers.each_value { |peer| peer.thread.join(5) }
        listener.join(5)
      end

      def stop
        @stopping = true
        @tick << :stop
        @peers.each_value { |peer| peer.wake << :stop }
      end

      private

      def log(message) = @logger&.info("[vs-replicate] #{message}")

      # Claims left by crashed claimants (§10): asked of their nodes, briefly connected.
      def free_claims(local)
        return if local.select_value("SELECT count(*) FROM #{SCHEMA}.vs_claims WHERE created_at < now() - interval '#{Claims::STALE} seconds'").to_i.zero?
        conns = Node.peers(local).to_h do |origin, _, info|
          [ origin, (Sql.peer(info, @peer_credentials) rescue nil) ]
        end.compact
        freed = Claims.cleanup!(local, conns)
        log("freed #{freed} stale claim(s)") if freed.positive?
      ensure
        conns&.each_value(&:close)
      end

      def run_hooks
        @on_applied&.call
      rescue StandardError => e
        @errors << e
        log("hooks: #{e.class}: #{e.message.lines.first&.strip}")
      end

      # A sender for each active peer; a removed one's stops.
      def refresh_peers(local)
        current = Node.peers(local).select { |_, _, info| info }.to_h { |origin, node, info| [ origin, [ node, info ] ] }
        (@peers.keys - current.keys).each do |origin|
          peer = @peers.delete(origin)
          peer.stopping = true
          peer.wake << :stop
          log("#{peer.node} left")
        end
        current.each do |origin, (node, info)|
          next if @peers.key?(origin) && @peers[origin].conninfo == info && @peers[origin].thread&.alive?
          if (old = @peers.delete(origin))
            old.stopping = true
            old.wake << :stop
          end
          peer = Peer.new(origin: origin, node: node, conninfo: info, wake: Queue.new, stopping: false)
          peer.thread = Thread.new { peer_loop(peer) }
          @peers[origin] = peer
        end
      end

      # Commits here wake the senders at once (the poll is only the fallback).
      # A lost connection (the database restarted, the connection killed):
      # listening again, and everyone woken for what was missed meanwhile.
      def listen_loop
        until @stopping
          begin
            conn = Sql.connect(@local_conninfo)
            conn.execute('LISTEN vs_committed')
            conn.execute('LISTEN vs_applied')
            wake_all
            until @stopping
              channel = conn.pg.wait_for_notify(1) # (a second at most, so stop is prompt)
              if channel == 'vs_committed'
                @peers.each_value { |peer| peer.wake << :commit if peer.wake.empty? }
                @tick << :committed if @tick.empty? # (a job queued here: dispatch it now)
              elsif channel == 'vs_applied'
                @tick << :applied if @tick.empty? # the main loop runs the hooks
              end
            end
          rescue PG::Error => e
            log("listening: #{e.message.lines.first&.strip}; again in #{LISTEN_RETRY}s")
            sleep LISTEN_RETRY unless @stopping
          ensure
            conn&.close rescue nil
            conn = nil
          end
        end
      end

      def wake_all
        @peers.each_value { |peer| peer.wake << :commit if peer.wake.empty? }
        @tick << :applied if @tick.empty?
      end

      def peer_loop(peer)
        attempt = 0
        until @stopping || peer.stopping
          begin
            local = Sql.connect(@local_conninfo)
            remote = Sql.peer(peer.conninfo, @peer_credentials)
            sender = Sender.new(local, remote, peer_origin: peer.origin)
            silent = Clock.silent_for(local, peer.origin) # (since its last answer: before this one is recorded)
            sender.hello! # (measures its clock before the backlogs are exchanged, §5.4)
            if Clock.reconnected!(local, peer.origin, silent, sender.clock_offset)
              log("#{peer.node}'s clock is #{Clock.span(sender.clock_offset)} #{sender.clock_offset.positive? ? 'ahead of' : 'behind'} this node's on reconnecting after #{Alerts.duration(silent)}")
            end
            Status.contact!(local, peer.origin)
            log("connected to #{peer.node}")
            attempt = 0
            until @stopping || peer.stopping
              sent = sender.deliver!
              log("#{sent} transaction(s) to #{peer.node}") if sent.positive?
              sender.hello! if sent.zero? || sender.hello_age > HELLO_EVERY # (an idle peer: still in touch, its positions fresh; a busy one: its clock)
              Status.contact!(local, peer.origin)
              peer.wake.pop(timeout: @poll)
            end
          rescue StandardError => e # (a bug included: logged, retried; never this peer's sender gone for good)
            @errors << e
            text = e.is_a?(PG::Error) || e.is_a?(Refused) ? e.message.lines.first.to_s.strip : "#{e.class}: #{e.message.lines.first.to_s.strip}"
            log("#{peer.node}: #{text}")
            log(e.backtrace.first(5).join("\n")) unless e.is_a?(PG::Error) || e.is_a?(Refused)
            begin
              status_conn = local && !local.pg.finished? ? local : Sql.connect(@local_conninfo)
              Status.error!(status_conn, peer.origin, text)
            rescue PG::Error
              nil # this node's own database unreachable: nothing to record it in
            ensure
              status_conn&.close unless status_conn.equal?(local)
            end
            # the backoff, whole: commits here wake senders, and must not turn
            # it into a retry per commit (only stopping ends it early)
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + BACKOFF[[ attempt, BACKOFF.size - 1 ].min]
            until @stopping || peer.stopping || (left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) <= 0
              peer.wake.pop(timeout: left)
            end
            attempt += 1
          ensure
            local&.close
            remote&.close
          end
        end
      end
    end
  end
end
