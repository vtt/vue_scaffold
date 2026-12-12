# Multi-master replication (docs/design/replication.md): an optional module,
# off unless an app sets it up. Nodes apply each other's changes directly in
# each other's databases; conflicts are settled by last write wins, per column.
module VueScaffold
  module Replication
    autoload :Sql, 'vue_scaffold/replication/sql'
    autoload :Schema, 'vue_scaffold/replication/schema'
    autoload :Attach, 'vue_scaffold/replication/attach'
    autoload :Node, 'vue_scaffold/replication/node'
    autoload :Version, 'vue_scaffold/replication/version'
    autoload :Sender, 'vue_scaffold/replication/sender'
    autoload :Replicator, 'vue_scaffold/replication/replicator'
    autoload :Settings, 'vue_scaffold/replication/settings'
    autoload :Health, 'vue_scaffold/replication/health'
    autoload :Hooks, 'vue_scaffold/replication/hooks'

    # A peer refused a batch or a call (wrong epoch, not active, paused).
    class Refused < StandardError
      attr_reader :status

      def initialize(status, message = nil)
        @status = status
        super(message || status)
      end
    end

    module_function

    # config/replication.yml for this environment, or nil (replication off).
    def settings = (defined?(@settings) ? @settings : (@settings = Settings.load))
    def enabled? = !settings.nil?

    # This node's own database, from the app's database configuration.
    def local_conninfo
      c = ActiveRecord::Base.connection_db_config.configuration_hash
      { host: c[:host], port: c[:port], dbname: c[:database], user: c[:username], password: c[:password] }
        .compact.map { |k, v| "#{k}=#{v}" }.join(' ')
    end

    # Installs (or upgrades) the tables and functions and attaches the
    # replicated tables: after migrations and at setup.
    def prepare!(conn = ActiveRecord::Base.connection)
      install!(conn)
      attach_all!(conn, local: settings&.local_tables || [], local_columns: settings&.local_columns || {})
    end

    # Marks the work in the block as splittable (§7.4): one transaction only
    # for speed, its rows independent of each other (emptying a recycle bin of
    # unrelated records, a bulk cleanup), so peers may apply it in parts as it
    # arrives. Without this, a transaction is applied all at once everywhere.
    def splittable(&block)
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SET LOCAL vs.splittable = 'on'")
        block.call
      end
    end

    # Installs the gem's replication tables and functions (idempotent).
    def install!(conn) = Schema.install!(conn)

    # Attaches every replicated table (§4): uuid-keyed tables except `local`.
    # local_columns: { "schema.table" => [columns] }.
    def attach_all!(conn, schemas: nil, local: [], local_columns: {})
      tables = [ Schema::MEMBERSHIP ] + Attach.candidates(conn, schemas: schemas, local: local)
      tables.each { |table| Attach.add_column!(conn, table) } # parents' first: triggers read them
      tables.each { |table| Attach.attach!(conn, table, local_columns: local_columns.fetch(table, []), dispatch: false) }
      Attach.dispatch!(conn)
    end
  end
end
