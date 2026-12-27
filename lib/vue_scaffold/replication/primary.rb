# A block of code on the primary (docs/design/replication-routing.md §6):
# every node writes its own database as usual, and a block that needs one
# database's guarantees (a lock, a unique check, the latest value) runs its
# database work on the primary the replicators chose, while this node is
# exclusive (§5: a strict majority agrees on that primary).
#
#   VueScaffold::Replication.on_primary do
#     invoice.lock!                     # (read again from the primary, and locked there)
#     invoice.update!(paid: true)
#     ReceiptJob.perform_later(invoice.id)  # queued on the primary, with the data
#   end
#
#   VueScaffold::Replication.on_primary(timeout: 10_000) { ... }  # waiting up to 10 s (ms)
#
# - Before the block: not exclusive (a split, a tie, the seconds of a
#   switch), or the primary's database out of reach: tried again every 200 ms
#   until `timeout` (ms; replication.yml primary: timeout, 3 s by default),
#   then NotExclusive (controllers answer 503, jobs retry_on it). Once the
#   block has started it isn't run again: a failure is raised as it is.
# - The block runs in one transaction on the primary's database (every
#   query, the gem's own and the job queue's included: ActiveRecord::Base is
#   switched), limited to lock_max (5 s): it starts only while exclusivity
#   lasts at least that long, so no lock taken in it outlives the primary's
#   turn (§5.3). Over lock_max it's rolled back.
# - The Ruby runs here; only the database work goes to the primary. Records
#   loaded before the block were read here: reload them inside (lock! does).
# - Replication off, or a node without peers: the block runs in a
#   transaction on this database, as on one server. Nested: the outer one's.
# - or_here: true: no primary within the timeout, the block runs here
#   instead (in a transaction on this database), for work better done
#   with this node's guarantees alone than not at all (a count kept
#   cluster-wide when it can be). Never after the block started on the
#   primary (PrimaryLost as ever).
#
#   VueScaffold::Replication.locally { record.with_lock { ... } }
#
# A row lock meant for this node's database alone (what it guards is this
# node's: a job in its own queue, a burst too long for lock_max): not
# reported as a lock outside on_primary (§6.3).
module VueScaffold
  module Replication
    # On_primary couldn't run its block: this node not exclusive, or the
    # primary's database out of reach, for the whole timeout.
    class NotExclusive < StandardError
      def initialize(message = nil)
        super(message || I18n.t('replication.not_exclusive', default: 'This action is unavailable while the servers reconnect. Please try again in a few minutes.'))
      end
    end

    # A row lock taken outside on_primary in a cluster (§6.3): it locks this
    # node's database only, so it doesn't keep out the other nodes' writers.
    class LockOutsidePrimary < StandardError; end

    # On_primary's block lost the primary's database partway: it may or may
    # not have committed (raised as it is, never run again).
    class PrimaryLost < StandardError
      def initialize(message = nil)
        super(message || I18n.t('replication.primary_lost', default: 'The server lost its connection to the database. Please check whether your change was saved, and try again.'))
      end
    end

    module Primary
      module_function

      RETRY_EVERY = 0.2
      KEY = :vs_on_primary
      LOCAL_KEY = :vs_locally

      # Errors meaning the primary's database couldn't be reached (before the
      # block). NoDatabaseError too: Rails raises it for any connection refused
      # with the database's name in the message, a pg_hba.conf refusal ("no
      # pg_hba.conf entry for host ..., database ...") as well as a database
      # that isn't there (found in production: or_here never ran here).
      UNREACHABLE = [ ActiveRecord::ConnectionNotEstablished, ActiveRecord::NoDatabaseError, PG::ConnectionBad, PG::UnableToSend ].freeze
      PROBE_EVERY = 60 # unreachable_primary asks again after this (seconds)

      def settings = @settings || Replication.settings&.primary || (@defaults ||= Routing::Settings.new)

      # (tests: other timings than replication.yml's; nil: back to them)
      def settings=(value)
        @settings = value
      end

      def inside? = ActiveSupport::IsolatedExecutionState[KEY] ? true : false

      def run(timeout: nil, or_here: false, &block)
        raise ArgumentError, 'on_primary needs a block' unless block
        return yield if inside?
        config = settings
        state = local_state(ActiveRecord::Base.connection, config)
        return marked { ActiveRecord::Base.transaction(&block) } if state.nil? || state[:alone]
        if ActiveRecord::Base.connection.transaction_open?
          # (its locks would last until the outer transaction ends, past lock_max: §5.3)
          raise ArgumentError, 'on_primary inside a transaction already open on this database: call it outside (before the save, not in its callbacks)'
        end
        deadline = monotonic + (timeout ? timeout.to_f / 1000 : config.timeout)
        refused = nil # (the last reason the primary's database couldn't be reached: for the log)
        loop do
          target = begin
            choose(config)
          rescue *UNREACHABLE
            nil
          end
          if target
            started = false
            begin
              return within(target, config) do
                started = true
                block.call
              end
            rescue *UNREACHABLE, Moved => e
              raise PrimaryLost if started && !e.is_a?(Moved) # (the block ran, perhaps committed: never twice)
              forget(target[:shard])
              refused = reason(e)
            end
          end
          if monotonic >= deadline
            why = refused ? "the primary's database out of reach (#{refused})" : 'no primary'
            unless or_here
              log(:warn, "on_primary: #{why} within the timeout: NotExclusive")
              raise NotExclusive
            end
            log(refused ? :warn : :info, "on_primary: #{why} within the timeout, run on this node (or_here)")
            return marked { ActiveRecord::Base.transaction(&block) }
          end
          sleep((deadline - monotonic).clamp(0, RETRY_EVERY))
        end
      end

      # Can this process open the primary's database the way on_primary does?
      # nil: yes, or there's none to open (replication off, no peers, this
      # node the primary or voting for none); else [node, the error]: the
      # replication alert primary_refused and the status task. Asked at most
      # every PROBE_EVERY seconds (a connection to a peer, perhaps slow).
      def unreachable_primary(config = settings, now: monotonic)
        return @probed[:result] if @probed && now - @probed[:at] < PROBE_EVERY
        result = begin
          state = local_state(ActiveRecord::Base.connection, config)
          if state && !state[:alone] && state[:vote] && state[:vote] != state[:me] && state[:node]
            shard = shard_for(state[:node], state[:conninfo])
            begin
              ActiveRecord::Base.connected_to(role: :writing, shard: shard) { ActiveRecord::Base.connection.select_value('SELECT 1') }
              nil
            rescue *UNREACHABLE => e
              forget(shard)
              [ state[:node], reason(e) ]
            end
          end
        end
        @probed = { at: now, result: result }
        result
      end

      # (tests: asked afresh)
      def forget_probe! = @probed = nil

      # PostgreSQL's own words (Rails' NoDatabaseError says "Database not
      # found" for a pg_hba.conf refusal too): the first line, without the
      # address it was tried at again (with SSL, then without)
      def reason(error)
        cause = error.cause.is_a?(PG::Error) ? error.cause : error
        cause.message.to_s.lines.map(&:strip).find(&:present?).to_s.sub(/, (?:SSL|no|GSS) encryption\z/, '').truncate(300)
      end

      def log(level, message) = (defined?(Rails) ? Rails.logger : nil)&.public_send(level, "[vs-replication] #{message}")

      # a lock meant for this node's database alone (not reported, §6.3)
      def locally
        was = ActiveSupport::IsolatedExecutionState[LOCAL_KEY]
        ActiveSupport::IsolatedExecutionState[LOCAL_KEY] = true
        yield
      ensure
        ActiveSupport::IsolatedExecutionState[LOCAL_KEY] = was
      end

      def marked
        ActiveSupport::IsolatedExecutionState[KEY] = true
        yield
      ensure
        ActiveSupport::IsolatedExecutionState[KEY] = nil
      end

      # Is this node exclusive now (§5.1), with lock_max to spare? Replication
      # off, or no peers: yes.
      def exclusive?(conn = ActiveRecord::Base.connection, config = settings)
        state = local_state(conn, config)
        state.nil? || state[:alone] || state[:exclusive]
      end

      # Where the block goes now, or nil while this node isn't exclusive:
      # {shard:, origin:, epoch:} (shard nil: this database).
      def choose(config)
        state = local_state(ActiveRecord::Base.connection, config)
        return { shard: nil } if state.nil? || state[:alone]
        return nil unless state[:exclusive]
        return { shard: nil, origin: state[:me], epoch: state[:epoch] } if state[:vote] == state[:me]
        { shard: shard_for(state[:node], state[:conninfo]), origin: state[:vote], epoch: state[:epoch] }
      end

      # This node's view (vs_state, written by its replicator), or nil when
      # replication isn't installed here.
      def local_state(conn, config)
        return nil unless installed?(conn)
        row = conn.select_rows(<<~SQL).first or return nil
          SELECT st.origin, st.epoch, st.vote, coalesce(st.exclusive_until > clock_timestamp() + interval '#{config.lock_max} seconds', false),
                 n.node, n.conninfo, NOT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_nodes p WHERE p.state = 'active' AND p.origin <> st.origin)
          FROM #{SCHEMA}.vs_state st LEFT JOIN #{SCHEMA}.vs_nodes n ON n.origin = st.vote AND n.state = 'active'
        SQL
        truth = ->(v) { [ true, 't', 'true' ].include?(v) }
        { me: row[0].to_i, epoch: row[1], vote: row[2]&.to_i, exclusive: truth[row[3]], node: row[4], conninfo: row[5], alone: truth[row[6]] }
      end

      def installed?(conn)
        @installed ||= {}
        @installed[conn.pool.db_config.name] ||= conn.select_value("SELECT to_regclass('#{SCHEMA}.vs_state') IS NOT NULL").then { |v| [ true, 't', 'true' ].include?(v) || nil }
      end

      class Moved < StandardError; end

      # The block in a transaction on the target's database, limited to lock_max.
      def within(target, config, &block)
        run_block = -> { marked { transaction(target, config, &block) } }
        target[:shard] ? ActiveRecord::Base.connected_to(role: :writing, shard: target[:shard], &run_block) : run_block.call
      end

      def transaction(target, config)
        started = monotonic
        ActiveRecord::Base.transaction do
          conn = ActiveRecord::Base.connection
          limit!(conn, config.lock_max)
          if target[:origin] # (the database reached is the one voted for, of this cluster)
            origin, epoch = conn.select_rows("SELECT origin, epoch FROM #{SCHEMA}.vs_state").first
            raise Moved, "expected origin #{target[:origin]}, reached #{origin}" unless origin.to_i == target[:origin] && epoch == target[:epoch]
          end
          result = yield
          raise NotExclusive, "on_primary: the block took over lock_max (#{config.lock_max}s): rolled back" if monotonic - started > config.lock_max
          result
        end
      end

      # (PostgreSQL ends the session when it's over: a COMMIT arriving later is refused)
      def limit!(conn, seconds) = conn.execute("SET LOCAL transaction_timeout = #{(seconds * 1000).to_i}")

      SHARDS = Mutex.new

      # A shard of ActiveRecord::Base for a node's database: this app's
      # database settings (its role and password, the same on every node),
      # at the node's mesh address (vs_nodes). Made the first time it's used.
      def shard_for(node, conninfo)
        name = :"vs_#{node}"
        SHARDS.synchronize do
          @shards ||= {}
          return name if @shards[name] == conninfo
          parts = conninfo.to_s.split.to_h { |kv| kv.split('=', 2) }
          base = ActiveRecord::Base.connection_db_config # (this node's own: the one in use outside the block)
          config = base.configuration_hash.merge(host: parts['host'], port: parts['port']&.to_i, database: parts['dbname']).compact
          ActiveRecord::Base.connection_handler.establish_connection(
            ActiveRecord::DatabaseConfigurations::HashConfig.new(base.env_name, "#{base.name}_vs_#{node}", config),
            owner_name: ActiveRecord::Base, role: :writing, shard: name
          )
          @shards[name] = conninfo
          name
        end
      end

      # A shard whose connection failed: made afresh next time (its address may have changed).
      def forget(shard)
        return unless shard
        SHARDS.synchronize { @shards&.delete(shard) }
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # Row locks outside on_primary, in a cluster (§6.3): logged, or raised
      # (development and test by default), per replication.yml's primary
      # locks_outside. Not the job queue's polling (SKIP LOCKED: local by
      # nature), nor replication's own tables. Advisory locks aren't seen.
      LOCKING = /\bFOR\s+(?:NO\s+KEY\s+)?(?:UPDATE|SHARE)\b/i
      CLUSTER_TTL = 60

      def watch_locks!
        @watching ||= Mutex.new
        @watching.synchronize do
          return if @watched
          @watched = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
            lock_outside!(payload)
          end
        end
      end

      def lock_outside!(payload)
        sql = payload[:sql].to_s
        return unless sql.include?('FOR ') && sql.match?(LOCKING)
        return if inside? || ActiveSupport::IsolatedExecutionState[LOCAL_KEY] || payload[:name] == 'SCHEMA' || sql.match?(/SKIP\s+LOCKED/i) || sql.include?("#{SCHEMA}.vs_")
        rule = settings.locks_outside_rule
        return if rule == 'ignore' || !cluster?(payload[:connection])
        message = 'A row lock outside VueScaffold::Replication.on_primary, in a cluster: it holds on this node\'s database only, ' \
                  "so the other nodes' writers aren't kept out. Put the locking code in an on_primary block (replication-routing.md §6): #{sql[0, 200]}"
        raise LockOutsidePrimary, message if rule == 'raise'
        @logged ||= {}
        key = sql[0, 120]
        return if @logged[key] && monotonic - @logged[key] < 3600
        @logged[key] = monotonic
        (defined?(Rails) ? Rails.logger : nil)&.warn("[vs-replication] #{message}")
      end

      # This node has active peers (per database, asked again every minute;
      # not from inside a statement's own notification more than once).
      def cluster?(conn)
        return false if conn.nil?
        key = conn.pool.db_config.name
        @cluster ||= {}
        known, at = @cluster[key]
        return known if at && monotonic - at < CLUSTER_TTL
        return false if Thread.current[:vs_asking_cluster]
        Thread.current[:vs_asking_cluster] = true
        known = installed?(conn) &&
                [ true, 't', 'true' ].include?(conn.select_value("SELECT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_nodes n, #{SCHEMA}.vs_state st WHERE n.state = 'active' AND n.origin <> st.origin)"))
        @cluster[key] = [ known, monotonic ]
        known
      ensure
        Thread.current[:vs_asking_cluster] = nil
      end

      # (tests)
      def unwatch_locks!
        ActiveSupport::Notifications.unsubscribe(@watched) if @watched
        @watched = nil
        @cluster = nil
      end
    end
  end
end
