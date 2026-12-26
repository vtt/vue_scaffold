# config/replication.yml (§3.1), per environment:
#
#   production:
#     node: fsn
#     address: 10.77.0.1            # this node's PostgreSQL on the mesh (host[:port])
#     password: <%= Rails.application.credentials.replication_password %>
#     seeds: [ 10.77.0.2 ]
#     keep: 7d                      # at least 3d (MIN_KEEP)
#     alerts:                         # alert emails (§15.1)
#       to: [ ops@example.org ]       # absent: recorded, not emailed (a boot warning); []: none, on purpose (alerts_to: [...], the same)
#       delay: 30m                    # on this long before it's emailed (a blip that clears sooner: none)
#       repeat: 24h                   # emailed again while it lasts (0: never)
#       level: all                    # all, or critical (stopped, unreachable, diverged...: Alerts::CRITICAL)
#     check_at: '03:30'               # the daily consistency check with the peers after this node (false: never)
#     primary: { priority: [ fsn, hel ] }  # which node on_primary blocks use (replication-routing.md §3.1)
#
# Absent file (or no section for the environment): replication is off.
# Only this node's own facts: what replication does differently for some
# tables (local tables and columns, indexes not claimed, column groups,
# jsonb kept whole) is the app's code's, declared on its models
# (Declarations), the same on every node.
module VueScaffold
  module Replication
    class Settings
      DEFAULT_PORT = 5432

      # REPLICATION_CONFIG: another file (several nodes on one machine, tests).
      def self.load(path = ENV['REPLICATION_CONFIG'].presence || Rails.root.join('config/replication.yml'), env = Rails.env)
        return nil unless File.exist?(path)
        all = YAML.safe_load(ERB.new(File.read(path)).result, aliases: true) || {}
        section = all[env.to_s]
        section && new(section)
      end

      attr_reader :node, :address, :password, :seeds, :keep_seconds, :jobs_owner, :alerts_to, :alerts_delay, :alerts_repeat, :alerts_level, :check_at, :primary

      ALERT_LEVELS = %w[all critical].freeze

      # (once here; now the code's: Declarations)
      MOVED = { 'local_tables' => 'vs_local_table', 'local_columns' => 'vs_local_columns', 'unique_after_the_fact' => 'vs_unique_after_the_fact',
                'column_groups' => 'vs_column_group', 'jsonb_whole' => 'vs_jsonb_whole' }.freeze

      def initialize(hash)
        h = hash.transform_keys(&:to_s)
        @node = h.fetch('node').to_s
        raise ArgumentError, "replication.yml: node #{@node.inspect} isn't [a-z0-9_]{1,32}" unless @node.match?(/\A[a-z0-9_]{1,32}\z/)
        @address = h.fetch('address').to_s
        @password = h['password'].to_s
        @seeds = Array(h['seeds']).map(&:to_s)
        @keep_seconds = duration(h.fetch('keep', '7d'), 'keep')
        Replication.check_keep!(@keep_seconds, 'replication.yml')
        if (moved = MOVED.keys & h.keys).any?
          raise ArgumentError, "replication.yml: #{moved.join(', ')} moved to the app's code, the same on every node: " \
                               "#{moved.map { |k| MOVED[k] }.join(', ')} on its models (VueScaffold::Replication::Declarations); take them out of this file"
        end
        @jobs_owner = (h['jobs'] || {})['owner']&.to_s # vs_replicated owner jobs without their own (§14)
        # alert emails (§15.1): who (absent: no one, a boot warning; [] none), after
        # how long on, how often again, which
        alerts = h['alerts'] || {}
        raise ArgumentError, "replication.yml alerts: to, delay, repeat, level (a mapping), not #{alerts.inspect}" unless alerts.is_a?(Hash)
        alerts = alerts.transform_keys(&:to_s)
        raise ArgumentError, "replication.yml alerts: #{(alerts.keys - %w[to delay repeat level]).join(', ')} unknown (to, delay, repeat, level)" if (alerts.keys - %w[to delay repeat level]).any?
        raise ArgumentError, 'replication.yml: alerts_to and alerts: to, one of them' if h.key?('alerts_to') && alerts.key?('to')
        to = alerts.key?('to') ? alerts['to'] : h['alerts_to']
        @alerts_to = alerts.key?('to') || h.key?('alerts_to') ? Array(to).map(&:to_s) : nil
        @alerts_delay = duration(alerts.fetch('delay', '30m'), 'alerts delay')
        @alerts_repeat = duration(alerts.fetch('repeat', '24h'), 'alerts repeat')
        @alerts_level = alerts.fetch('level', 'all').to_s
        raise ArgumentError, "replication.yml alerts level: #{ALERT_LEVELS.join(' or ')}, not #{@alerts_level.inspect}" unless ALERT_LEVELS.include?(@alerts_level)
        # the daily consistency check (§15): "HH:MM" (default 03:30), false never
        @check_at = h['check_at'] == false ? false : h['check_at']&.to_s
        raise ArgumentError, "replication.yml check_at: HH:MM or false, not #{h['check_at'].inspect}" if @check_at && !@check_at.match?(/\A\d{1,2}:\d{2}\z/)
        raise ArgumentError, 'replication.yml: routing is now primary (priority, lease, switch_after, failback_after, lock_max, timeout, locks_outside)' if h.key?('routing')
        @primary = Routing::Settings.new(h['primary'])
      end

      # How peers reach a node's database: host and port on the mesh, the app's
      # database name; the role and password are added when connecting.
      # ("host:port/database": a database of another name, as several nodes on
      # one machine have.)
      def self.address_conninfo(address, database)
        hostport, name = address.split('/', 2)
        host, port = hostport.split(':')
        "host=#{host} port=#{port || DEFAULT_PORT} dbname=#{name.presence || database}"
      end

      def peer_credentials = "user=#{Schema.peer_role} password=#{@password}"

      private

      def duration(value, name)
        return value.to_i if value.is_a?(Integer)
        match = value.to_s.match(/\A(\d+)\s*([smhd]?)\z/) or raise ArgumentError, "replication.yml #{name}: a duration (30m, 24h, 7d), not #{value.inspect}"
        number, unit = match.captures
        number.to_i * { '' => 1, 's' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400 }.fetch(unit)
      end
    end
  end
end
