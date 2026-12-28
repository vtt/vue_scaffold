require 'open3'

# Clocks (§5.2-§5.4). Every vs_hello reply carries the peer's clock (its
# vs_clock(), its own, the floor left out; a sender says hello at least
# once a minute, busy or not); with the round trip the sender estimates the
# peer's offset from this node's, kept in
# admin.vs_peer_status. A node's own offset is measured against the median
# of every clock it measures (its own included), so the node that's wrong is
# the one flagged (Alerts): over 100 ms a warning on the status page, over
# 1 s an alert, over 60 s an alert as a fault (changes are still applied).
#
# While a peer is cut off, the replicator logs this host's time service every
# minute (admin.vs_clock_log); on reconnecting, the first hello measures the
# offset before the backlogs are exchanged, and clocks over 1 s apart are
# recorded (admin.vs_clock_events: an alert for a day) and the conflicts
# merging that split made between writes closer than that are marked.
module VueScaffold
  module Replication
    module Clock
      module_function

      WARN_MS = 100
      ALERT_MS = 1_000
      FAULT_MS = 60_000
      FRESH = 5 * 60         # a measurement older than this says nothing
      MAX_RTT_MS = 500       # a slower round trip measures too loosely
      SPLIT = 60             # a peer not answering this long: on reconnecting, a split
      EVENT_ALERT = 24 * 60 * 60 # a split's clocks found apart: an alert this long
      MERGE = 60 * 60        # conflicts recorded this long after reconnecting come from the split
      KEEP_LOG = 30          # days
      LEAD_MAX_MS = 60 * 60 * 1000 # a peer further ahead is followed this far only (a broken clock: the fault alert)

      # A version (or vs_now()) to ms since 1970.
      def ms(version) = (version.to_i >> 20) + Schema::EPOCH_MS

      def wall_ms = Process.clock_gettime(Process::CLOCK_REALTIME, :float_millisecond)

      # Runs a quick call returning the remote clock (a vs_now()), as [offset
      # of that clock from this host's wall clock (ms), round trip (ms)]: read
      # halfway, within half the round trip.
      def measure
        t0 = wall_ms
        now = yield
        t1 = wall_ms
        return nil unless now
        [ ms(now) - ((t0 + t1) / 2.0), t1 - t0 ]
      end

      # This node's database clock (what stamps its versions) minus this host's.
      # (its own clock, vs_clock(): the floor left out, as peers measure it)
      def local_offset(conn) = measure { conn.select_value("SELECT #{SCHEMA}.vs_clock()") }&.first

      def record!(conn, peer, offset_ms, rtt_ms)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_peer_status (peer, clock_offset_ms, clock_rtt_ms, clock_at) VALUES (#{peer.to_i}, #{offset_ms.round}, #{rtt_ms.round}, now())
          ON CONFLICT (peer) DO UPDATE SET clock_offset_ms = EXCLUDED.clock_offset_ms, clock_rtt_ms = EXCLUDED.clock_rtt_ms, clock_at = now()
        SQL
        follow!(conn)
      end

      # The clock's floor (§5.2): vs_state.clock_lead_ms, how far the
      # furthest-ahead active peer was last measured ahead (however long ago:
      # one cut off since keeps its writes from then, still to arrive), 0
      # under WARN_MS, at most LEAD_MAX_MS. vs_now() stamps versions no
      # earlier than this node's clock plus it: a write here after measuring
      # a peer compares later than the peer's writes up to then, wherever its
      # clock is (found by the soak: a primary 5 minutes ahead, cut off, its
      # last writes arriving after the new primary's and winning, the
      # primary's counter put back). Measured again (a clock put right), it
      # drops back.
      def follow!(conn)
        conn.execute(<<~SQL)
          WITH lead AS (
            SELECT CASE WHEN coalesce(max(p.clock_offset_ms), 0) < #{WARN_MS} THEN 0 ELSE least(max(p.clock_offset_ms), #{LEAD_MAX_MS}) END AS ms
            FROM #{SCHEMA}.vs_peer_status p JOIN #{SCHEMA}.vs_nodes n ON n.origin = p.peer AND n.state = 'active'
            WHERE p.clock_offset_ms IS NOT NULL AND p.peer <> (SELECT origin FROM #{SCHEMA}.vs_state)
          )
          UPDATE #{SCHEMA}.vs_state SET clock_lead_ms = lead.ms FROM lead WHERE clock_lead_ms <> lead.ms
        SQL
      end

      # The floor in force: ms ahead of this node's own clock.
      def lead(conn) = conn.select_value("SELECT clock_lead_ms FROM #{SCHEMA}.vs_state").to_i

      # {origin => offset_ms}: each active peer's clock measured lately (the peer's minus this node's).
      def offsets(conn)
        conn.select_rows(<<~SQL).to_h { |peer, offset| [ peer.to_i, offset.to_i ] }
          SELECT p.peer, p.clock_offset_ms FROM #{SCHEMA}.vs_peer_status p JOIN #{SCHEMA}.vs_nodes n ON n.origin = p.peer AND n.state = 'active'
          WHERE p.clock_offset_ms IS NOT NULL AND p.clock_at > now() - interval '#{FRESH} seconds'
        SQL
      end

      # This node's clock against the others': {offset: ms (positive: ahead),
      # nodes: how many clocks compared, pair: two only (which is wrong can't
      # be told)}, or nil when no peer was measured lately.
      def own(conn)
        offsets = self.offsets(conn)
        return nil if offsets.empty?
        return { offset: -offsets.values.first, nodes: 2, pair: true } if offsets.size == 1 # (the whole gap)
        values = ([ 0 ] + offsets.values).sort
        mid = values.size / 2
        median = values.size.odd? ? values[mid] : (values[mid - 1] + values[mid]) / 2.0
        { offset: -median.round, nodes: values.size, pair: false }
      end

      # 340 ms, 4.2 s, 5.0 min, 2.1 h
      def span(ms)
        ms = ms.abs
        return "#{ms.round} ms" if ms < 1_000
        return "#{(ms / 1000.0).round(1)} s" if ms < 120_000
        return "#{(ms / 60_000.0).round(1)} min" if ms < 7_200_000
        "#{(ms / 3_600_000.0).round(1)} h"
      end

      # This host's time service: {synchronised:, source:, offset_ms:}
      # (chrony's own account; else systemd's yes or no; else nothing known).
      def time_service
        out, ok = run('chronyc', '-c', 'tracking')
        if ok && (f = out.lines.first.to_s.strip.split(',')).size >= 14
          return { synchronised: f[13] != 'Not synchronised' && f[2].to_i.positive?, source: f[1], offset_ms: f[4].to_f * 1000 }
        end
        out, ok = run('timedatectl', 'show', '-p', 'NTPSynchronized', '--value')
        return { synchronised: out.strip == 'yes', source: 'timedatectl', offset_ms: nil } if ok && %w[yes no].include?(out.strip)
        { synchronised: nil, source: nil, offset_ms: nil }
      end

      # [output, whether it succeeded]; a command not installed: [nil, false]
      def run(*command)
        out, status = Open3.capture2e(*command)
        [ out, status.success? ]
      rescue SystemCallError
        [ nil, false ]
      end

      # Whether a peer is cut off now (not answered for SPLIT seconds).
      def cut_off?(conn)
        conn.select_value(<<~SQL).to_i.positive?
          SELECT count(*) FROM #{SCHEMA}.vs_nodes n LEFT JOIN #{SCHEMA}.vs_peer_status p ON p.peer = n.origin
          WHERE n.state = 'active' AND n.origin <> (SELECT origin FROM #{SCHEMA}.vs_state)
            AND (p.contacted_at IS NULL OR p.contacted_at < now() - interval '#{SPLIT} seconds')
        SQL
      end

      # A row of the clock log; old ones go.
      def log!(conn, service: time_service)
        db = local_offset(conn)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_clock_log (synchronised, source, service_offset_ms, db_offset_ms)
          VALUES (#{service[:synchronised].nil? ? 'NULL' : service[:synchronised]}, #{conn.quote(service[:source])},
                  #{service[:offset_ms] || 'NULL'}, #{db ? db.round : 'NULL'})
        SQL
        conn.execute("DELETE FROM #{SCHEMA}.vs_clock_log WHERE at < now() - interval '#{KEEP_LOG} days'")
      end

      # What the clock log says of this node's time service from `from` to now.
      def service_during(conn, from)
        rows = conn.select_rows("SELECT at, synchronised FROM #{SCHEMA}.vs_clock_log WHERE at >= #{conn.quote(from)} ORDER BY at")
        return 'no record of its time service (the replicator was down?)' if rows.empty?
        lost = rows.find { |_, sync| sync == false || sync == 'f' }
        return "its time service lost sync at #{Time.parse(lost[0].to_s).utc.strftime('%F %H:%M')} UTC" if lost
        return 'no time service found to ask' if rows.all? { |_, sync| sync.nil? }
        'its time service synchronised throughout'
      end

      # On reaching a peer again: the seconds since its last answer before (a
      # split when over SPLIT), read before contact is recorded.
      def silent_for(conn, peer)
        conn.select_value("SELECT extract(epoch FROM now() - contacted_at) FROM #{SCHEMA}.vs_peer_status WHERE peer = #{peer.to_i}")&.to_f
      end

      # Reconnected after a split with clocks offset_ms apart: recorded when over ALERT_MS.
      def reconnected!(conn, peer, silent, offset_ms)
        return false unless silent && silent >= SPLIT && offset_ms && offset_ms.abs >= ALERT_MS
        from = conn.select_value("SELECT now() - interval '#{silent.round} seconds'")
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_clock_events (peer, split_from, offset_ms, service)
          VALUES (#{peer.to_i}, #{conn.quote(from)}, #{offset_ms.round}, #{conn.quote(service_during(conn, from))})
        SQL
        true
      end

      # Splits of the last day whose clocks were found apart: [[peer node, split_from, reconnected_at, offset_ms, service]].
      def events(conn)
        conn.select_rows(<<~SQL)
          SELECT n.node, e.split_from, e.reconnected_at, e.offset_ms, e.service FROM #{SCHEMA}.vs_clock_events e
          JOIN #{SCHEMA}.vs_nodes n ON n.origin = e.peer
          WHERE e.reconnected_at > now() - interval '#{EVENT_ALERT} seconds' ORDER BY e.reconnected_at
        SQL
      end

      # Marks the conflicts recorded while merging a split whose clocks were
      # apart, between writes closer in time than the offset (both versions
      # known), or any recorded then (not). Returns how many.
      def mark_conflicts!(conn)
        conn.select_rows(<<~SQL).sum do |id, node, from, to, offset|
          SELECT e.id, n.node, e.split_from, e.reconnected_at, e.offset_ms FROM #{SCHEMA}.vs_clock_events e
          JOIN #{SCHEMA}.vs_nodes n ON n.origin = e.peer
          WHERE e.reconnected_at > now() - interval '#{MERGE + 600} seconds'
        SQL
          offset = offset.to_i.abs
          note = "Clocks #{span(offset)} apart on reconnecting to #{node} after a split (#{Time.parse(from.to_s).utc.strftime('%F %H:%M')} UTC): " \
                 "this may have been decided the wrong way"
          apart = lambda { |a, b| "abs(((detail->>'#{a}')::bigint >> 20) - ((detail->>'#{b}')::bigint >> 20)) < #{offset}" }
          conn.execute(<<~SQL).cmd_tuples
            UPDATE #{SCHEMA}.vs_conflicts SET clock_note = #{conn.quote(note)}
            WHERE clock_note IS NULL AND created_at >= #{conn.quote(from)} AND created_at <= #{conn.quote(to)}::timestamptz + interval '#{MERGE} seconds'
              AND CASE
                WHEN kind = 'overwritten' AND (detail->>'lost_version')::bigint > 0 THEN #{apart.call('version', 'lost_version')}
                WHEN kind = 'edit_lost_to_delete' THEN #{apart.call('delete_version', 'edit_version')}
                ELSE true END
          SQL
        end
      end
    end
  end
end
