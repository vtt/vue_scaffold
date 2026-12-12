# config/replication.yml (§3.1), per environment:
#
#   production:
#     node: fsn
#     address: 10.77.0.1            # this node's PostgreSQL on the mesh (host[:port])
#     password: <%= Rails.application.credentials.replication_password %>
#     seeds: [ 10.77.0.2 ]
#     keep: 7d                      # at least 3d (MIN_KEEP)
#     local_tables: [ app.node_cache ]
#     local_columns: { app.folders: [ total_count, unread_count ] }
#     unique_after_the_fact: { app.memberships: [ app.index_memberships_on_group_id_and_user_id ] }
#     column_groups: { app.events: [ [ starts_on, ends_on ] ] }   # won or lost together (multi-column CHECKs are, always)
#     jsonb_whole: { app.documents: [ layout ] }                  # kept as one value (other jsonb columns merge by key)
#     alerts_to: [ ops@example.org ]  # alert emails (absent: the site admins; []: none)
#     check_at: '03:30'               # the daily consistency check with the peers after this node (false: never)
#
# Absent file (or no section for the environment): replication is off.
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

      attr_reader :node, :address, :password, :seeds, :keep_seconds, :local_tables, :local_columns, :unique_after_the_fact,
                  :column_groups, :jsonb_whole, :jobs_owner, :alerts_to, :check_at

      def initialize(hash)
        h = hash.transform_keys(&:to_s)
        @node = h.fetch('node').to_s
        raise ArgumentError, "replication.yml: node #{@node.inspect} isn't [a-z0-9_]{1,32}" unless @node.match?(/\A[a-z0-9_]{1,32}\z/)
        @address = h.fetch('address').to_s
        @password = h['password'].to_s
        @seeds = Array(h['seeds']).map(&:to_s)
        @keep_seconds = duration(h.fetch('keep', '7d'))
        Replication.check_keep!(@keep_seconds, 'replication.yml')
        @local_tables = Array(h['local_tables']).map(&:to_s)
        @local_columns = (h['local_columns'] || {}).to_h { |table, cols| [ table.to_s, Array(cols).map(&:to_s) ] }
        # unique indexes not claimed (§10): bulk-written ones, settled when changes meet
        @unique_after_the_fact = (h['unique_after_the_fact'] || {}).to_h { |table, ixs| [ table.to_s, Array(ixs).map(&:to_s) ] }
        @column_groups = (h['column_groups'] || {}).to_h { |table, groups| [ table.to_s, Array(groups).map { |g| Array(g).map(&:to_s) } ] }
        @jsonb_whole = (h['jsonb_whole'] || {}).to_h { |table, cols| [ table.to_s, Array(cols).map(&:to_s) ] }
        @jobs_owner = (h['jobs'] || {})['owner']&.to_s # vs_replicated owner jobs without their own (§14)
        # who gets alert emails (§15): absent, the site admins; [] none
        @alerts_to = h.key?('alerts_to') ? Array(h['alerts_to']).map(&:to_s) : nil
        # the daily consistency check (§15): "HH:MM" (default 03:30), false never
        @check_at = h['check_at'] == false ? false : h['check_at']&.to_s
        raise ArgumentError, "replication.yml check_at: HH:MM or false, not #{h['check_at'].inspect}" if @check_at && !@check_at.match?(/\A\d{1,2}:\d{2}\z/)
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

      def peer_credentials = "user=#{Schema::PEER_ROLE} password=#{@password}"

      private

      def duration(value)
        return value.to_i if value.is_a?(Integer)
        match = value.to_s.match(/\A(\d+)\s*([smhd]?)\z/) or raise ArgumentError, "replication.yml: keep #{value.inspect}"
        number, unit = match.captures
        number.to_i * { '' => 1, 's' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400 }.fetch(unit)
      end
    end
  end
end
