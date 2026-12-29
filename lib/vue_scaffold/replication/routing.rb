require 'digest'
require 'json'

# One primary for blocks of code that need it (docs/design/
# replication-routing.md): the settings (§3.1) and the election (§3.2, §5), as
# plain Ruby on a monotonic clock so the rules are tested without servers.
# Voting (voting.rb) runs it in the replicator against the databases;
# Replication.on_primary (primary.rb) uses its outcome.
module VueScaffold
  module Replication
    module Routing
      # replication.yml's `primary:` section (§3.1); every key optional.
      class Settings
        KEYS = %w[priority lease switch_after failback_after lock_max timeout locks_outside].freeze
        LOCKS_OUTSIDE = %w[log raise ignore].freeze

        attr_reader :priority, :lease, :switch_after, :failback_after, :lock_max, :timeout, :locks_outside

        def initialize(hash = nil)
          h = (hash || {}).transform_keys(&:to_s)
          unknown = h.keys - KEYS
          raise ArgumentError, "replication.yml primary: unknown #{unknown.join(', ')} (#{KEYS.join(', ')})" if unknown.any?
          @priority = Array(h['priority']).map(&:to_s)
          raise ArgumentError, "replication.yml primary priority: a node twice (#{@priority.inspect})" if @priority.uniq.size != @priority.size
          @lease = Routing.seconds(h.fetch('lease', '10s'), 'lease')
          @switch_after = Routing.seconds(h.fetch('switch_after', '15s'), 'switch_after')
          @failback_after = h['failback_after'] == false ? false : Routing.seconds(h.fetch('failback_after', '5m'), 'failback_after')
          @lock_max = Routing.seconds(h.fetch('lock_max', '5s'), 'lock_max')
          # on_primary's wait for exclusivity (and the primary's database) by default, in seconds
          @timeout = Routing.seconds(h.fetch('timeout', '3s'), 'timeout')
          # a lock taken outside on_primary in a cluster (§6.3): logged, raised, or ignored; default
          # raised in development and test, logged elsewhere
          @locks_outside = h['locks_outside']&.to_s
          raise ArgumentError, "replication.yml primary locks_outside: #{LOCKS_OUTSIDE.join(', ')}" if @locks_outside && !LOCKS_OUTSIDE.include?(@locks_outside)
          # votes are read every max(lease/4, 1 s) and exclusivity worked out
          # every second, written half a second short: up to 2.5 s of a lease
          # gone before it's renewed. Under 4 s, the primary lapsed for part of
          # every second (found in CI: a 2 s lease, exclusive half the time)
          raise ArgumentError, 'replication.yml primary lease: at least 4s' if @lease < 4
          # §5.3: the old primary stops being exclusive (lease) and its
          # blocks end (lock_max) before the others switch
          if @switch_after < @lease + @lock_max
            raise ArgumentError, "replication.yml primary: switch_after (#{@switch_after}s) must be at least lease + lock_max (#{@lease + @lock_max}s)"
          end
        end

        # What must be the same on every node (§3.1): compared in each vote
        # (vs_state.routing). Timings included: a lease one node counts
        # longer than another promises would break §5.2.
        def digest
          @digest ||= 'v1:' + Digest::SHA256.hexdigest(JSON.generate([ @priority, @lease, @switch_after, @failback_after, @lock_max ]))[0, 16]
        end

        # How often a replicator reads its peers' votes: a few times a lease,
        # so a vote read is seldom near its end.
        def vote_every = [ @lease / 4.0, 1.0 ].max

        # A peer counts as reached when it answered a vote this recently.
        def reach_window = vote_every * 2.5

        def locks_outside_rule
          @locks_outside || (defined?(Rails) && (Rails.env.development? || Rails.env.test?) ? 'raise' : 'log')
        end
      end

      # This node's routing as its replicator last recorded it (vs_state), or
      # nil before it has: {primary: (node), primary_origin:,
      # exclusive:, exclusive_until:, withdrawing:, not_exclusive_since:,
      # disagree_since:, routed_at:, digest:}.
      def self.state(conn)
        row = conn.select_rows(<<~SQL).first
          SELECT st.routing, st.vote, n.node, coalesce(st.exclusive_until > now(), false), st.exclusive_until,
                 st.vote_withdrawn_at IS NOT NULL, st.not_exclusive_since, st.disagree_since, st.routed_at
          FROM #{SCHEMA}.vs_state st LEFT JOIN #{SCHEMA}.vs_nodes n ON n.origin = st.vote AND n.state = 'active'
        SQL
        return nil unless row && row[0]
        time = ->(v) { v && (v.to_s == 'infinity' ? Float::INFINITY : Time.parse(v.to_s)) }
        until_ = time[row[4]]
        { digest: row[0], primary_origin: row[1]&.to_i, primary: row[2],
          exclusive: [ true, 't', 'true' ].include?(row[3]),
          exclusive_until: until_ == Float::INFINITY ? 'infinity' : until_&.utc&.iso8601(3),
          withdrawing: [ true, 't', 'true' ].include?(row[5]), not_exclusive_since: time[row[6]], disagree_since: time[row[7]], routed_at: time[row[8]] }
      end

      # Each active peer's and witness's vote as last read here:
      # {origin => {vote:, node: (the primary's), eligible:, routing:, at:, witness:}}.
      def self.votes(conn)
        conn.select_rows(<<~SQL).to_h do |peer, vote, node, eligible, routing, at, witness|
          SELECT s.peer, s.vote, n.node, s.vote_eligible, s.vote_routing, s.vote_at, p.state = 'witness'
          FROM #{SCHEMA}.vs_peer_status s
          JOIN #{SCHEMA}.vs_nodes p ON p.origin = s.peer AND p.state IN ('active', 'witness') -- (a removed one's last vote left out)
          LEFT JOIN #{SCHEMA}.vs_nodes n ON n.origin = s.vote AND n.state = 'active'
          WHERE s.vote_at IS NOT NULL
        SQL
          [ peer.to_i, { vote: vote&.to_i, node: node, eligible: [ true, 't', 'true' ].include?(eligible), routing: routing, at: Time.parse(at.to_s),
                         witness: [ true, 't', 'true' ].include?(witness) } ]
        end
      end

      def self.seconds(value, name)
        return value.to_f if value.is_a?(Numeric)
        match = value.to_s.match(/\A(\d+(?:\.\d+)?)\s*(ms|s|m|h)?\z/) or raise ArgumentError, "replication.yml routing #{name}: a duration (10s, 5m), not #{value.inspect}"
        number, unit = match.captures
        number.to_f * { nil => 1, 'ms' => 0.001, 's' => 1, 'm' => 60, 'h' => 3600 }.fetch(unit)
      end

      # A peer's vote as this node last read it (§5.2): sent_at, when the
      # question went out, and answered_at, on this node's monotonic clock.
      # vote: the origin it backs (nil: none, or withdrawing); eligible: an
      # active node not catching up; same_settings: its routing digest
      # (routing) is ours.
      # catching: active but catching up (design §15), the reason it isn't eligible
      Observation = Struct.new(:vote, :eligible, :same_settings, :routing, :sent_at, :answered_at, :catching, keyword_init: true)

      # One node's election (§3.2) and exclusivity (§5.1): `step` each turn
      # with what the node knows now; it remembers since when each member has
      # been fit or unfit to be primary (hysteresis, failback). Times are
      # seconds on one monotonic clock.
      class Election
        START_WAIT = 60 # a vote only once every peer answered, or after this
        # the primary reached but catching up: kept this long (not switch_after).
        # A replicator just started catches up until it reaches a peer, up to
        # Node::CATCH_UP_STARTING: a deploy restarting every node at once had
        # them all catching up past switch_after (VPN app, 2026-12-28)
        CATCHING_GRACE = 60

        Result = Struct.new(:wanted, :exclusive_until, :reached, :disagree, :settings_differ, keyword_init: true)

        def initialize(settings, me:, started_at:)
          @settings = settings
          @me = me
          @started_at = started_at
          @fit_since = {}
          @unfit_since = {}
        end

        # now: monotonic seconds. members: the active members' origins (this
        # node's included). order: every member in priority order. peers:
        # {origin => Observation}. own_active: this node active (not stopped
        # or joining: those vote for no one); own_eligible: and not catching
        # up. vote: this node's current vote (nil: none). witnesses: the
        # witnesses' origins (§10), their observations in peers too: counted
        # for the majority only.
        # Returns the vote wanted now (the caller changes to it when the lease
        # allows, §5.2), and exclusive_until for the current vote.
        def step(now:, members:, order:, peers:, own_eligible:, vote:, own_active: true, witnesses: [])
          reached = members.select { |o| o == @me || answered?(peers[o], now) }
          fit = members.select do |o|
            if o == @me then own_active && own_eligible
            else reached.include?(o) && peers[o].eligible && peers[o].same_settings
            end
          end
          members.each do |o|
            if fit.include?(o)
              @fit_since[o] ||= now
              @unfit_since.delete(o)
            else
              @unfit_since[o] ||= now
              @fit_since.delete(o)
            end
          end
          (@fit_since.keys - members).each { |o| @fit_since.delete(o) }
          (@unfit_since.keys - members).each { |o| @unfit_since.delete(o) }

          differ = reached.reject { |o| o == @me || peers[o].same_settings }
          ready = (@ready ||= reached.size == members.size || now - @started_at >= START_WAIT) # (once: starting only)
          # the first fit; with none fit, the first reached and active (every
          # node catching up: a cluster starting, a deploy restarting every
          # replicator), so that all choose the same one: each fell back on
          # itself, three votes apart, no primary until failback (found by the
          # soak, 2026-12-28; the VPN app's 5.5 minutes); else itself (a node
          # always reaches itself: cut off from everyone, it serves its side)
          available = members.select do |o|
            if o == @me then own_active
            else reached.include?(o) && peers[o].same_settings && (peers[o].eligible || peers[o].catching)
            end
          end
          candidate = order.find { |o| fit.include?(o) } || order.find { |o| available.include?(o) } || @me
          until_ = exclusive_until(now, members, witnesses, peers, vote, reached)
          # a vote unbacked for switch_after goes to the primary a majority of
          # the others already back, when there is one; else the candidate
          target = backed_elsewhere(now, members, witnesses, peers, reached) || candidate
          # this node's vote without a majority behind it, since (nil: backed, or none)
          @unbacked_since = vote && until_.nil? ? (@unbacked_since || now) : nil
          wanted =
            if differ.any? || !own_active then nil # (settings apart: votes for no one, §3.1)
            # starting: the vote it had (kept in vs_state), not none: a restart
            # chooses nothing new, so keeping it is safe, and withdrawing it
            # cost a minute without a primary on every restart while a node was
            # down (every peer never answering: START_WAIT; found by the soak,
            # replicators killed every few seconds, no primary for 26 minutes)
            elsif !ready then vote
            elsif vote.nil? || !members.include?(vote) then candidate
            elsif leave?(vote, candidate, fit, reached, peers, own_active, own_eligible, now) then candidate
            elsif unbacked?(vote, target, now) then target
            elsif (back = failback(order, vote, now)) then back
            else vote
            end
          votes = reached.reject { |o| o == @me }.map { |o| peers[o].vote }.compact.uniq
          Result.new(wanted: wanted, exclusive_until: until_, reached: reached,
                     disagree: (votes + [ vote ].compact).uniq.size > 1, settings_differ: differ)
        end

        private

        def answered?(obs, now) = obs&.answered_at && now - obs.answered_at <= @settings.reach_window

        def unfit_for(origin, now) = @unfit_since[origin] ? now - @unfit_since[origin] : 0

        # Leave the current primary for the candidate? Unfit for switch_after
        # (reached but catching up: CATCHING_GRACE), and, while it's still
        # reached, only for a candidate that is fit itself: with no node fit
        # (every replicator just restarted, all catching up) each fell back on
        # itself, three votes apart, kept until failback (VPN app, 2026-12-28).
        # Out of reach, the candidate as ever (cut off: this node serves its side).
        def leave?(vote, candidate, fit, reached, peers, own_active, own_eligible, now)
          return false if candidate == vote
          catching = vote == @me ? own_active && !own_eligible : reached.include?(vote) && peers[vote]&.catching
          return false if unfit_for(vote, now) < (catching ? [ CATCHING_GRACE, @settings.switch_after ].max : @settings.switch_after)
          fit.include?(candidate) || !reached.include?(vote)
        end

        # A vote no majority has backed for switch_after: there's no primary
        # to keep. The target: the primary a majority of the others back
        # already, or with none, the candidate, which every node works out the
        # same from the same facts. Kept, the nodes stayed apart until
        # failback: votes split by faults (each node on its own after a
        # three-way split, a deploy restarting every replicator), five minutes
        # without a primary (found by the soak, 2026-12-28). A node back from a
        # split's minority side, or rebooted, on its own vote, joins the
        # majority's primary: the candidate alone kept the first in priority
        # on itself (fit, so its own candidate) until failback, five minutes
        # apart with primary_disagree (maintenance or a reboot of that node).
        # Not at once: a failback moves the nodes one by one, and a node just
        # moved, its new vote not yet backed, would go back to the others' old one.
        def unbacked?(vote, target, now)
          target != vote && @unbacked_since && now - @unbacked_since >= @settings.switch_after
        end

        # The primary a strict majority of the members and witnesses back
        # without this node (their votes counted until asked for plus the
        # lease, as for exclusivity, §5.1), when this node reaches it; else nil.
        def backed_elsewhere(now, members, witnesses, peers, reached)
          needed = (members.size + witnesses.size) / 2 + 1
          counts = (members.reject { |o| o == @me } + witnesses).each_with_object(Hash.new(0)) do |o, tally|
            obs = peers[o]
            next unless obs&.vote && (obs.same_settings || witnesses.include?(o)) && obs.sent_at && obs.sent_at + @settings.lease > now
            tally[obs.vote] += 1
          end
          counts.find { |primary, count| count >= needed && members.include?(primary) && reached.include?(primary) }&.first
        end

        # A node earlier in priority than the primary, fit for failback_after.
        def failback(order, vote, now)
          return nil unless @settings.failback_after
          order.take_while { |o| o != vote }.find { |o| @fit_since[o] && now - @fit_since[o] >= @settings.failback_after }
        end

        # §5.1: this node has a vote, reaches that primary, and a strict
        # majority of the members (itself included) back it, each vote counted
        # until it was asked for plus the lease (§5.2). The moment the majority
        # would lapse; nil when it doesn't hold. A cluster of one: for ever.
        def exclusive_until(now, members, witnesses, peers, vote, reached)
          return nil unless vote && members.include?(@me) && reached.include?(vote)
          needed = (members.size + witnesses.size) / 2 + 1
          backing = (members.reject { |o| o == @me } + witnesses).filter_map do |o|
            obs = peers[o]
            next unless obs&.vote == vote && (obs.same_settings || witnesses.include?(o)) && obs.sent_at
            until_ = obs.sent_at + @settings.lease
            until_ if until_ > now
          end
          return nil if backing.size + 1 < needed
          lapse = ([ Float::INFINITY ] + backing.sort.reverse)[needed - 1]
          if vote != @me # (and reaching the primary: its own answer no older than a lease)
            reach = peers[vote]&.sent_at
            return nil unless reach && reach + @settings.lease > now
            lapse = [ lapse, reach + @settings.lease ].min
          end
          lapse
        end
      end
    end
  end
end
