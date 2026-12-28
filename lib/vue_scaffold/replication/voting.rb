# The replicator's part in choosing the primary (docs/design/replication-routing.md):
# reads each peer's vote every few seconds (vs_vote, §5.2), runs the election
# (Routing::Election) every second, and records the outcome in this node's
# vs_state: its vote, and until when it's exclusive, in this database's
# clock. Replication.on_primary reads them from there.
#
# Changing a vote (§5.2): answering a vote promises it for a lease. So a node
# first withdraws it (its answers say none from then on), waits until a lease
# has passed since the last answer that carried it, and only then votes anew.
#
# A node without peers votes for itself and is exclusive for ever.
module VueScaffold
  module Replication
    class Voting
      TURN = 1.0
      # exclusive_until written this much short: this database's clock is read
      # a moment after the monotonic one the moment was worked out on
      MARGIN = 0.5
      PEER_TIMEOUT = 5

      attr_reader :errors

      def initialize(local_conninfo, settings, peer_credentials: nil, logger: nil, clock: nil)
        @local_conninfo = local_conninfo
        @settings = settings
        @peer_credentials = peer_credentials
        @logger = logger
        @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @observations = {}
        @mutex = Mutex.new
        @voters = {}
        @wake = Queue.new
        @stopping = false
        @errors = Queue.new
      end

      def run
        local = nil
        until @stopping
          begin
            local ||= Sql.connect(@local_conninfo)
            turn(local)
          rescue StandardError => e # (never ends on an error: tried again next turn)
            failed!(e, 'routing')
            local&.close
            local = nil
          end
          @wake.pop(timeout: TURN)
        end
        @voters.values.each { |v| v[:wake] << :stop }
        @voters.values.each { |v| v[:thread].join(PEER_TIMEOUT + 1) }
      ensure
        local&.close
      end

      def stop
        @stopping = true
        @wake << :stop
        @voters.values.each do |v| # (a copy: the voting thread may be changing them)
          v[:stopping] = true
          v[:wake] << :stop
        end
      end

      # One turn: the settings' digest, the election, the vote changed when the
      # lease allows, exclusive_until and the peers' votes recorded.
      def turn(local)
        me = Node.state(local) or return
        s = SCHEMA
        local.execute("UPDATE #{s}.vs_state SET routing = #{local.quote(@settings.digest)} WHERE routing IS DISTINCT FROM #{local.quote(@settings.digest)}")
        peers = Node.peers(local)
        witnesses = Witness.all(local) # (§10: asked for this node's vote, counted for majorities only)
        refresh_voters(peers.map { |p| p + [ false ] } + witnesses.map { |w| w + [ true ] }, me)
        @started_at ||= @clock.call
        @election ||= Routing::Election.new(@settings, me: me[:origin], started_at: @started_at)
        vote, withdrawing, free, catching = local.select_rows(<<~SQL).first
          SELECT vote, vote_withdrawn_at IS NOT NULL,
                 vote_read_at IS NULL OR now() - vote_read_at > interval '#{@settings.lease} seconds',
                 catching_up_since IS NOT NULL AND behind_at > now() - interval '#{Node::CATCH_UP_FRESH} seconds'
          FROM #{s}.vs_state
        SQL
        vote = vote&.to_i
        withdrawing, free, catching = [ withdrawing, free, catching ].map { |v| [ true, 't', 'true' ].include?(v) }
        members = [ me[:origin] ] + peers.map(&:first)
        names = { me[:origin] => me[:node] }.merge(peers.to_h { |origin, node, _| [ origin, node ] })
        listed = @settings.priority.filter_map { |name| names.key(name) }
        order = listed + (members.sort - listed)
        now = @clock.call
        observed = @mutex.synchronize { @observations.slice(*(members + witnesses.map(&:first))) }
        names.merge!(witnesses.to_h { |origin, node, _| [ origin, node ] })
        result = @election.step(now: now, members: members, order: order, peers: observed, own_active: me[:state] == 'active',
                                own_eligible: !catching, vote: vote, witnesses: witnesses.map(&:first))

        changed = false
        if result.wanted == vote
          local.execute("UPDATE #{s}.vs_state SET vote_withdrawn_at = NULL") if withdrawing # (wanted again: kept)
          withdrawing = false
        elsif vote && !withdrawing
          local.execute("UPDATE #{s}.vs_state SET vote_withdrawn_at = now(), exclusive_until = NULL")
          log("withdrawing the vote for #{names[vote]}#{" (for #{names[result.wanted]})" if result.wanted}")
          withdrawing = true
        elsif vote.nil? || free
          done = local.select_value(<<~SQL)
            UPDATE #{s}.vs_state SET vote = #{result.wanted || 'NULL'}, vote_since = #{result.wanted ? 'now()' : 'NULL'},
                   vote_withdrawn_at = NULL, vote_read_at = NULL, exclusive_until = NULL
            WHERE vote_read_at IS NULL OR now() - vote_read_at > interval '#{@settings.lease} seconds'
            RETURNING true
          SQL
          if done
            log(result.wanted ? "voting for #{names[result.wanted]}#{" (was #{names[vote]})" if vote}" : "no vote (was #{names[vote]})#{': routing settings differ from ' + result.settings_differ.map { |o| names[o] }.join(', ') if result.settings_differ.any?}")
            changed = true
            withdrawing = false
          end
        end

        # what the witnesses are asked for from now on: this node's vote, not one being withdrawn
        @asking_for = changed ? result.wanted : (withdrawing ? nil : vote)
        until_ = changed || withdrawing ? nil : result.exclusive_until
        exclusive = if until_.nil? then 'NULL'
                    elsif until_ == Float::INFINITY then "'infinity'"
                    else "now() + interval '#{format('%.3f', until_ - now - MARGIN)} seconds'"
                    end
        local.execute(<<~SQL)
          UPDATE #{s}.vs_state SET exclusive_until = #{exclusive},
                 not_exclusive_since = #{until_ ? 'NULL' : 'coalesce(not_exclusive_since, now())'},
                 disagree_since = #{result.disagree ? 'coalesce(disagree_since, now())' : 'NULL'}, routed_at = now()
        SQL
        now_exclusive = !until_.nil? && (until_ == Float::INFINITY || until_ - now > MARGIN)
        log(now_exclusive ? "exclusive (primary #{names[vote]})" : 'not exclusive') if @reported != now_exclusive
        @reported = now_exclusive
        record_votes(local, observed, now)
      end

      private

      def log(message) = @logger&.info("[vs-routing] #{message}")

      def failed!(error, where)
        @errors << error
        @errors.pop(true) while @errors.size > 100
        text = error.message.lines.first.to_s.strip
        log("#{where}: #{error.is_a?(PG::Error) ? text : "#{error.class}: #{text}"}") unless @failed == text
        @failed = text
      rescue StandardError
        nil
      end

      # Each peer's vote as last read, for the status page, health and alerts.
      def record_votes(local, observed, now)
        observed.each do |origin, obs|
          next unless obs.answered_at
          ago = format('%.3f', now - obs.answered_at)
          local.execute(<<~SQL)
            INSERT INTO #{SCHEMA}.vs_peer_status (peer, vote, vote_eligible, vote_routing, vote_at)
            VALUES (#{origin.to_i}, #{obs.vote || 'NULL'}, #{obs.eligible ? 'true' : 'false'}, #{local.quote(obs.routing)}, now() - interval '#{ago} seconds')
            ON CONFLICT (peer) DO UPDATE SET vote = EXCLUDED.vote, vote_eligible = EXCLUDED.vote_eligible,
              vote_routing = EXCLUDED.vote_routing, vote_at = EXCLUDED.vote_at
          SQL
        end
      end

      # A thread per active peer reading its vote, and per witness asking for
      # this node's (peers: [origin, node, conninfo, witness?]); a removed one's stops.
      def refresh_voters(peers, me)
        current = peers.select { |_, _, info, _| info }.to_h { |origin, node, info, witness| [ origin, [ node, info, witness ] ] }
        (@voters.keys - current.keys).each do |origin|
          voter = @voters.delete(origin)
          voter[:stopping] = true
          voter[:wake] << :stop
          @mutex.synchronize { @observations.delete(origin) }
        end
        current.each do |origin, (node, info, witness)|
          next if @voters[origin] && @voters[origin][:info] == info && @voters[origin][:thread].alive?
          if (old = @voters.delete(origin))
            old[:stopping] = true
            old[:wake] << :stop
          end
          voter = { info: info, node: node, wake: Queue.new, stopping: false, witness: witness }
          voter[:thread] = Thread.new { voter_loop(origin, voter, me) }
          @voters[origin] = voter
        end
      end

      def voter_loop(origin, voter, me)
        conn = nil
        until @stopping || voter[:stopping]
          begin
            conn ||= Sql.peer(voter[:info], @peer_credentials, statement_timeout: PEER_TIMEOUT, deadline: PEER_TIMEOUT)
            sent = @clock.call
            if voter[:witness]
              answer = Witness.ask(conn, epoch: me[:epoch], primary: @asking_for, me: me[:origin], lease: @settings.lease)
              answered = @clock.call
              raise "#{voter[:node]}: #{answer['status']}" unless answer['status'] == 'active'
              obs = Routing::Observation.new(vote: answer['vote']&.to_i, eligible: false, same_settings: false, routing: nil,
                                             sent_at: sent, answered_at: answered)
              @mutex.synchronize { @observations[origin] = obs }
              voter[:failed] = nil
              voter[:wake].pop(timeout: @settings.vote_every) unless @stopping || voter[:stopping]
              next
            end
            answer = JSON.parse(conn.exec_params("SELECT #{SCHEMA}.vs_vote($1::uuid)", [ me[:epoch] ]).getvalue(0, 0))
            answered = @clock.call
            raise "#{voter[:node]} answered as origin #{answer['origin']}" if answer['status'] == 'active' && answer['origin'].to_i != origin
            active = answer['status'] == 'active'
            obs = Routing::Observation.new(vote: active ? answer['vote']&.to_i : nil, eligible: active && !answer['catching'],
                                           catching: active && answer['catching'] ? true : false,
                                           same_settings: answer['routing'] == @settings.digest, routing: answer['routing'],
                                           sent_at: sent, answered_at: answered)
            @mutex.synchronize { @observations[origin] = obs }
            voter[:failed] = nil
          rescue StandardError => e # (its last vote lapses on its own: a lease after it was asked)
            text = e.message.lines.first.to_s.strip
            log("#{voter[:node]}'s vote: #{text}") unless voter[:failed] == text
            voter[:failed] = text
            conn&.close
            conn = nil
          end
          voter[:wake].pop(timeout: @settings.vote_every) unless @stopping || voter[:stopping]
        end
      ensure
        conn&.close
      end
    end
  end
end
