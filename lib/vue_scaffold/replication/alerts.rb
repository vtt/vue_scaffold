# Replication alerts (§15): what's wrong now, checked by the replicator (with
# its hooks, every poll), kept in admin.vs_alerts (the Alerts page), and
# emailed when an alert starts, daily while it lasts, and when it clears: to
# replication.yml's alerts_to, or else the site admins (alerts_to: [] sends
# none, as in development).
module VueScaffold
  module Replication
    module Alerts
      module_function

      UNREACHABLE = 10 * 60   # a peer not answering this long
      LACKING = 15 * 60       # a peer lacking this node's changes this long (while answering)
      HELD = 60 * 60          # changes waiting here for a row or parent this long
      REPEAT = 24 * 60 * 60   # an alert still on: emailed again after this

      # {key => message}: what's wrong now.
      def current(conn, now: Time.now)
        me = Node.state(conn) or return {}
        s = SCHEMA
        alerts = {}
        alerts['stopped'] = "This node (#{me[:node]}) is #{me[:state]}: #{me[:reason]}" unless me[:state] == 'active'
        status = Status.peers(conn)
        head = conn.select_value("SELECT max(seq) FROM #{s}.vs_transactions WHERE origin = #{me[:origin]}").to_i
        Node.peers(conn).each do |origin, node, _|
          peer = status[origin] || {}
          if peer[:error_since] && now - peer[:error_since] >= UNREACHABLE
            kind = peer[:error].to_s.match?(/\Apeer \d+: paused/) ? 'paused' : 'unreachable'
            alerts["#{kind}:#{node}"] =
              if kind == 'paused'
                "Delivery to #{node} is paused for #{duration(now - peer[:error_since])}: #{peer[:error]}"
              else
                "#{node} hasn't answered for #{duration(now - peer[:error_since])}: #{peer[:error]}"
              end
            next
          end
          acked = conn.select_value("SELECT seq FROM #{s}.vs_peer_positions WHERE peer = #{origin} AND origin = #{me[:origin]}").to_i
          oldest = conn.select_value("SELECT min(at) FROM #{s}.vs_transactions WHERE origin = #{me[:origin]} AND seq > #{acked} AND seq <= #{head}")
          next unless oldest && now - Time.parse(oldest.to_s) >= LACKING
          count = conn.select_value("SELECT count(*) FROM #{s}.vs_transactions WHERE origin = #{me[:origin]} AND seq > #{acked} AND seq <= #{head}").to_i
          alerts["lacking:#{node}"] = "#{node} lacks #{count} of this node's transactions, the oldest from #{duration(now - Time.parse(oldest.to_s))} ago"
        end
        held = conn.select_value("SELECT count(*) FROM #{s}.vs_held WHERE created_at < now() - interval '#{HELD} seconds'").to_i
        alerts['held'] = "#{held} change(s) held here for over an hour, waiting for a row or parent that hasn't arrived" if held.positive?
        # each peer's latest consistency check (§15)
        conn.select_rows(<<~SQL).each do |peer, state, mismatches, error, at|
          SELECT DISTINCT ON (peer) peer, state, mismatches, error, finished_at FROM #{s}.vs_checks
          WHERE state NOT IN ('running', 'unsettled', 'unreachable') ORDER BY peer, started_at DESC
        SQL
          case state
          when 'mismatch' then alerts["inconsistent:#{peer}"] = "#{mismatches} row(s) differ between this node and #{peer} (consistency check, #{at.to_s[0, 16]}): the Checks page lists them"
          when 'failed' then alerts["check_failed:#{peer}"] = "The consistency check with #{peer} failed: #{error}"
          end
        end
        if (catching = Node.catching_up(conn)) && now - catching[:since] >= Node::CATCH_UP_ALERT
          behind = catching[:behind] ? "#{catching[:behind]} transactions behind the others" : 'no peer reached yet'
          alerts['catching_up'] = "This node has been catching up for #{duration(now - catching[:since])} (#{behind})" +
                                  (catching[:serving] ? ': taking users all the same' : ': its health answers 503, users kept on the others')
        end
        clock_alerts(conn, alerts)
        if (keys = Attach.unindexed_foreign_keys(conn)).any?
          alerts['unindexed_fk'] = "#{keys.size} foreign key(s) of replicated tables have no index: #{Attach.describe_foreign_keys(keys)}. " \
                                   'Each delete of a parent row, here or applied from a peer, scans the whole child table, ' \
                                   'so catching up after a split slows as tables grow: add an index on each'
        end
        refusal_alerts(conn, alerts, now)
        settings_alerts(conn, alerts)
        routing_alerts(conn, alerts, now)
        jobs_alert(conn, alerts)
        alerts
      end

      # Replicated jobs (§14) that failed in the last day: checked with the
      # rest, whatever the nodes (one alone too), but the jobs' own failures
      # (their errors, the app's to see to), not replication's: which jobs,
      # how many of each, and the latest error.
      def jobs_alert(conn, alerts)
        failed = conn.select_rows(<<~SQL)
          SELECT job_class, count(*), (array_agg(error ORDER BY finished_at DESC))[1]
          FROM #{SCHEMA}.vs_jobs WHERE state = 'failed' AND finished_at > now() - interval '1 day'
          GROUP BY job_class ORDER BY count(*) DESC, job_class
        SQL
        return if failed.empty?
        total = failed.sum { |_, count, _| count.to_i }
        classes = failed.map { |job, count, _| count.to_i > 1 ? "#{job} ×#{count}" : job }.join(', ')
        error = failed.first[2].to_s.gsub(/\s+/, ' ').strip.sub(/\A\|+/, '')
        alerts['jobs_failed'] = "#{total} replicated job(s) failed in the last day: #{classes}" \
                                "#{" (the latest error: #{error.truncate(300)})" if error.present?}. " \
                                'A job-specific failure (the job itself, not replication between nodes): Replication > Jobs lists them'
      end

      # Writes refused for a unique value not claimed (Refusals), one alert
      # per index refused in the last day: what wrote it, and the ways out.
      def refusal_alerts(conn, alerts, now)
        Refusals.recent(conn).each do |table, index, count, first_at, last_at, source|
          last = now - Time.parse(last_at.to_s)
          alerts["refused:#{table}:#{index}"] =
            "#{count} write(s) to #{table} refused since #{Time.parse(first_at.to_s).utc.strftime('%F %H:%M')} UTC (the last #{duration(last)} ago): " \
            "a value of its unique index #{index} not claimed across the cluster, by a write that skips claims (insert_all, upsert_all, update_all, raw SQL)" \
            "#{", at #{source}" if source}. If a duplicate there just merges (a join table, a sync's copy), declare it on the model " \
            "(vs_unique_after_the_fact :#{index.split('.').last}), deploy and attach (bin/rails vue_scaffold:replication:attach); else claim the value first " \
            '(Replication::Claiming.claim!) or save the record through Active Record. (Replication::WriteCheck in the tests finds such writes before they ship)'
        end
      end

      # Each peer's table settings that differ from this node's, from the
      # latest consistency check with it (§15): the app's declarations as
      # attaching left them, so a node running other code, or not attached
      # since a deploy.
      def settings_alerts(conn, alerts)
        conn.select_rows(<<~SQL).each do |peer, settings|
          SELECT DISTINCT ON (peer) peer, settings FROM #{SCHEMA}.vs_checks
          WHERE state NOT IN ('running', 'unreachable') ORDER BY peer, started_at DESC
        SQL
          differences = JSON.parse(settings.to_s.presence || '[]')
          next if differences.empty?
          alerts["settings:#{peer}"] = "This node's replication settings differ from #{peer}'s (consistency check): " \
                                       "#{differences.map { |d| Consistency.describe_setting(d) }.join('; ')}. Every node must run the same code, " \
                                       'attached since its deploy (bin/rails vue_scaffold:replication:attach), or values one node claims another takes unclaimed, ' \
                                       'and columns one keeps local another overwrites'
        end
      end

      ROUTING = 2 * 60     # not exclusive, or the peers backing other primaries, this long (routing §7)
      VOTE_FRESH = 10 * 60 # a peer's vote read this recently counts for routing_settings

      # The primary (replication-routing.md §7): a peer whose primary
      # settings differ from this node's (every node votes for no one
      # meanwhile); this node not exclusive for two minutes (a split or a tie:
      # on_primary blocks refused here), or the peers it reaches backing
      # different primaries.
      def routing_alerts(conn, alerts, now)
        state = Routing.state(conn) or return
        votes = Routing.votes(conn)
        Witness.all(conn).each do |origin, node, _|
          at = votes.dig(origin, :at)
          next if at && now - at < UNREACHABLE
          alerts["witness_unreachable:#{node}"] = "The witness #{node} hasn't answered #{at ? "for #{duration(now - at)}" : 'yet'}: " \
                                                  'without its vote a split of this cluster may leave no majority, and on_primary blocks refused everywhere'
        end
        votes.each do |origin, vote|
          next if vote[:witness] || vote[:routing] == state[:digest] || now - vote[:at] > VOTE_FRESH
          peer = conn.select_value("SELECT node FROM #{SCHEMA}.vs_nodes WHERE origin = #{origin.to_i}") || "origin #{origin}"
          alerts["primary_settings:#{peer}"] = "#{peer}'s primary settings differ from this node's (#{vote[:routing] || 'none'}; here: #{state[:digest]}): " \
                                               "replication.yml's primary (priority and timings) must be the same on every node; until it is, no node votes for a primary and on_primary blocks are refused"
        end
        return unless Node.peers(conn).any?
        members = Node.peers(conn).size + 1 + Witness.all(conn).size
        if members.even?
          alerts['even_members'] = "This cluster has #{members} voting members (nodes and witnesses): a split into two halves leaves no majority, " \
                                   'and on_primary blocks are refused on both sides; a witness (bin/rails vue_scaffold:replication:witness) makes the count odd'
        end
        stale = state[:routed_at].nil? || now - state[:routed_at] >= ROUTING
        if stale
          alerts['no_majority'] = "This node's replicator hasn't voted for #{state[:routed_at] ? duration(now - state[:routed_at]) : 'a while'}: " \
                                  'it isn\'t exclusive, and on_primary blocks are refused here'
        elsif state[:not_exclusive_since] && now - state[:not_exclusive_since] >= ROUTING
          alerts['no_majority'] = "This node hasn't been exclusive for #{duration(now - state[:not_exclusive_since])}: no majority of the nodes agrees on its primary " \
                                  '(a split, a tie, or a primary out of reach); on_primary blocks are refused here meanwhile'
        end
        return unless state[:disagree_since] && now - state[:disagree_since] >= ROUTING
        votes = Routing.votes(conn).values.reject { |v| v[:witness] }.map { |v| v[:node] || 'none' }
        alerts['primary_disagree'] = "The nodes this one reaches have backed different primaries for #{duration(now - state[:disagree_since])} " \
                                     "(this node: #{state[:primary] || 'none'}; the others: #{votes.join(', ')})"
      end

      # This node's clock against the others' (§5.3: the median, so the node
      # that's wrong is the one flagged; two nodes: both, since which can't be
      # told), and splits whose clocks were found apart on reconnecting (§5.4).
      def clock_alerts(conn, alerts)
        if (clock = Clock.own(conn)) && clock[:offset].abs >= Clock::ALERT_MS
          off = Clock.span(clock[:offset])
          where = clock[:offset].positive? ? 'ahead of' : 'behind'
          said = if clock[:pair]
                   peer = conn.select_value("SELECT node FROM #{SCHEMA}.vs_nodes WHERE origin = #{Clock.offsets(conn).keys.first}")
                   "This node's clock and #{peer}'s are #{off} apart (two nodes: which is wrong can't be told)"
                 else
                   "This node's clock is #{off} #{where} the others' (the median of #{clock[:nodes]} nodes)"
                 end
          consequence = "concurrent writes less than #{off} apart may be decided the wrong way; check its time service (chronyc tracking)"
          if clock[:offset].abs >= Clock::FAULT_MS
            alerts['clock_fault'] = "#{said}: a fault: changes are still applied, but #{consequence}"
          else
            alerts['clock'] = "#{said}: #{consequence}"
          end
        end
        Clock.events(conn).each do |node, from, to, offset, service|
          alerts["clock_split:#{node}"] =
            "This node's and #{node}'s clocks were #{Clock.span(offset.to_i)} apart on reconnecting at #{Time.parse(to.to_s).utc.strftime('%F %H:%M')} UTC " \
            "after a split since #{Time.parse(from.to_s).utc.strftime('%F %H:%M')} UTC: conflicts from that split between writes less than " \
            "#{Clock.span(offset.to_i)} apart may have been decided the wrong way (marked on the Conflicts page); here, #{service}"
        end
      end

      # Records what's wrong now, clears what isn't, and emails what's new,
      # what's still on after REPEAT, and what cleared. Returns the alerts on.
      def check!(conn = ActiveRecord::Base.connection, now: Time.now)
        on = current(conn, now: now)
        s = SCHEMA
        existing = conn.select_rows("SELECT key, notified_at FROM #{s}.vs_alerts WHERE cleared_at IS NULL").to_h { |k, n| [ k, n && Time.parse(n.to_s) ] }
        to_send = []
        on.each do |key, message|
          if existing.key?(key)
            conn.execute("UPDATE #{s}.vs_alerts SET message = #{conn.quote(message)} WHERE key = #{conn.quote(key)} AND cleared_at IS NULL")
            to_send << [ key, message, false ] if existing[key].nil? || now - existing[key] >= REPEAT
          else
            conn.execute("INSERT INTO #{s}.vs_alerts (key, message) VALUES (#{conn.quote(key)}, #{conn.quote(message)})")
            to_send << [ key, message, false ]
          end
        end
        (existing.keys - on.keys).each do |key|
          message = conn.select_value("SELECT message FROM #{s}.vs_alerts WHERE key = #{conn.quote(key)} AND cleared_at IS NULL")
          conn.execute("UPDATE #{s}.vs_alerts SET cleared_at = now() WHERE key = #{conn.quote(key)} AND cleared_at IS NULL")
          to_send << [ key, message, true ]
        end
        notify(conn, to_send) if to_send.any?
        conn.execute("DELETE FROM #{s}.vs_alerts WHERE cleared_at < now() - interval '30 days'")
        on
      end

      def notify(conn, alerts)
        recipients = self.recipients
        if recipients.any?
          node = Node.state(conn)&.dig(:node)
          nodes = conn.select_values("SELECT node FROM #{SCHEMA}.vs_nodes WHERE state = 'active' ORDER BY origin")
          recipients.each { |email| VueScaffold::ReplicationMailer.alert_notice(email, node, alerts.map { |_, m, cleared| [ m, cleared ] }, nodes).deliver_later }
        end
        on = alerts.reject { |_, _, cleared| cleared }.map(&:first)
        conn.execute("UPDATE #{SCHEMA}.vs_alerts SET notified_at = now() WHERE cleared_at IS NULL AND key IN (#{on.map { |k| conn.quote(k) }.join(', ')})") if on.any?
      end

      # replication.yml's alerts_to (an empty list: none), or the site admins
      def recipients
        listed = Replication.settings&.alerts_to
        return listed unless listed.nil?
        VueScaffold::User.unscoped.where(admin: true, enabled: true).where.not(email: [ nil, '' ]).pluck(:email)
      end

      def duration(seconds)
        seconds = seconds.to_i
        return "#{seconds / 60} min" if seconds < 2 * 3600
        return "#{(seconds / 3600.0).round(1)} h" if seconds < 2 * 86_400
        "#{(seconds / 86_400.0).round(1)} days"
      end
    end
  end
end
