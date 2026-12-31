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
    autoload :Uniques, 'vue_scaffold/replication/uniques'
    autoload :Claims, 'vue_scaffold/replication/claims'
    autoload :Claiming, 'vue_scaffold/replication/claiming'
    autoload :WaitSettled, 'vue_scaffold/replication/wait_settled'
    autoload :Jobs, 'vue_scaffold/replication/jobs'
    autoload :Status, 'vue_scaffold/replication/status'
    autoload :Alerts, 'vue_scaffold/replication/alerts'
    autoload :Clock, 'vue_scaffold/replication/clock'
    autoload :Consistency, 'vue_scaffold/replication/consistency'
    autoload :Refusals, 'vue_scaffold/replication/refusals'
    autoload :Declarations, 'vue_scaffold/replication/declarations'
    autoload :WriteCheck, 'vue_scaffold/replication/write_check'
    autoload :Routing, 'vue_scaffold/replication/routing'
    autoload :Voting, 'vue_scaffold/replication/voting'
    autoload :Primary, 'vue_scaffold/replication/primary'
    autoload :Witness, 'vue_scaffold/replication/witness'
    autoload :NotExclusive, 'vue_scaffold/replication/primary'
    autoload :PrimaryLost, 'vue_scaffold/replication/primary'
    autoload :LockOutsidePrimary, 'vue_scaffold/replication/primary'

    require_relative 'replication/copy_tables' # (COPY_SKIP_DATA: what a node's copy leaves out)

    # A peer refused a batch or a call (wrong epoch, not active, paused).
    # The least `keep` (replication.yml) may be: 3 days (decided). Shorter
    # isn't practical in production: a node away over a long weekend would
    # need copying anew, and a copy must be joined within keep (§12.2). It
    # also keeps every join, its waits included, far inside keep.
    MIN_KEEP = 3 * 86_400

    def self.check_keep!(seconds, where)
      return if seconds.nil? || seconds >= MIN_KEEP
      raise ArgumentError, "#{where}: keep #{seconds}s is under 3 days, the least that's practical (a node away longer must be copied anew)"
    end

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

    # A block on the primary, while this node is exclusive (primary.rb).
    def on_primary(timeout: nil, or_here: false, &) = Primary.run(timeout: timeout, or_here: or_here, &)
    # A row lock meant for this node's database alone (primary.rb): not reported.
    def locally(&) = Primary.locally(&)
    def exclusive? = Primary.exclusive?
    def exclusive! = (exclusive? || raise(NotExclusive))

    # This node's own database, from the app's database configuration.
    def local_conninfo
      c = ActiveRecord::Base.connection_db_config.configuration_hash
      { host: c[:host], port: c[:port], dbname: c[:database], user: c[:username], password: c[:password] }
        .compact.map { |k, v| "#{k}=#{v}" }.join(' ')
    end

    # Installs (or upgrades) the tables and functions and attaches the
    # replicated tables as the app's code declares them (Declarations,
    # each name checked against the database first): after migrations and
    # at setup.
    def prepare!(conn = ActiveRecord::Base.connection)
      Declarations.verify!(conn)
      install!(conn)
      d = Declarations.lists
      attach_all!(conn, local: d[:local], local_columns: d[:local_columns], unique_opt_out: d[:unique_opt_out],
                        column_groups: d[:column_groups], jsonb_whole: d[:jsonb_whole], quiet_columns: d[:quiet_columns],
                        quiet_when_set: d[:quiet_when_set])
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

    # Has everything a split or an outage could hold back arrived, and does
    # the record (if given) still exist (§11.3)? True when replication is off.
    # For actions that can't be undone (a coupon, a payment): see vs_wait_settled.
    def settled?(record = nil)
      return true unless enabled?
      local = Sql.new(ActiveRecord::Base.connection.raw_connection)
      Claims.settled?(local, Claiming.peers.to_h) && (record.nil? || record.class.unscoped.exists?(record.id))
    end

    # Takes replication out of this database (turning it off for good, §12):
    # every table detached (its triggers gone, its __vs_sync__ column dropped),
    # then replication's own tables, sequences and functions. The vs_peer role
    # stays (it's the server's, shared by its databases). The app's data stays.
    def uninstall!(conn)
      tables = conn.select_values("SELECT name FROM #{SCHEMA}.vs_tables") rescue []
      tables.each do |table|
        next unless conn.select_value("SELECT to_regclass(#{conn.quote(table)}) IS NOT NULL").then { |v| [ true, 't', 'true' ].include?(v) }
        Attach.detach!(conn, table)
        conn.execute("ALTER TABLE #{table} DROP COLUMN IF EXISTS __vs_sync__")
      end
      conn.select_values(<<~SQL).each { |f| conn.execute("DROP FUNCTION IF EXISTS #{f} CASCADE") }
        SELECT p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = '#{SCHEMA}' AND p.proname LIKE 'vs\\_%' AND p.proname <> 'vs_uuidv7' -- (an older install's, not replication's)
      SQL
      conn.select_values(<<~SQL).each { |t| conn.execute("DROP TABLE IF EXISTS #{t} CASCADE") }
        SELECT n.nspname || '.' || c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = '#{SCHEMA}' AND c.relname LIKE 'vs\\_%' AND c.relkind IN ('r', 'p')
      SQL
      %w[vs_seq vs_n].each { |seq| conn.execute("DROP SEQUENCE IF EXISTS #{SCHEMA}.#{seq}") }
      # the status pages' menus (VueScaffold::Menus made them while it was on)
      if conn.select_value("SELECT to_regclass('#{SCHEMA}.menus') IS NOT NULL").then { |v| [ true, 't', 'true' ].include?(v) }
        conn.execute("DELETE FROM #{SCHEMA}.menus WHERE name LIKE 'replication.%'")
        conn.execute("DELETE FROM #{SCHEMA}.menus WHERE name = 'replication'")
      end
    end

    # Installs the gem's replication tables and functions (idempotent).
    def install!(conn) = Schema.install!(conn)

    # Attaches every replicated table (§4): uuid-keyed tables except `local`.
    # local_columns: { "schema.table" => [columns] }.
    def attach_all!(conn, schemas: nil, local: [], **options)
      attach_tables!(conn, [ Schema::MEMBERSHIP, Schema::JOBS ] + Attach.candidates(conn, schemas: schemas, local: local), **options)
    end

    # A schema change and the attach of the tables it changed, in one
    # transaction (the caller's: a migration's, §13). Attached only after
    # db:migrate, a column renamed or dropped refused every write to its
    # table until then: the capture trigger names each column (found by the
    # soak's rolling deploys). Only the tables the block changed (columns,
    # names, types; new ones) are attached: the block holds their locks
    # already, and the others' triggers aren't touched (attaching every table
    # would hold every one locked to the end of the migration). Nothing to do
    # before replication is installed. Options: as attach_all!'s; none, the
    # app's declarations (Declarations.lists).
    def migrating(conn, schemas: nil, **options)
      return yield unless [ true, 't', 'true' ].include?(conn.select_value("SELECT to_regclass('#{SCHEMA}.vs_tables') IS NOT NULL"))
      # deliveries wait for the migration's commit (vs_apply's lock, held to
      # the transaction's end): one that read the column names before it,
      # then waited for the table, wrote by the old ones after (found by the
      # check soak: a renamed column's value lost, its version under the old
      # name, two nodes apart for good). A long migration holds deliveries
      # up (they time out and are tried again).
      conn.execute("SELECT pg_advisory_xact_lock(#{Schema::APPLY_LOCK})")
      Attach.rebase_all_columns!(conn) # (a copy restored here: its column maps renumbered before the change)
      before = Attach.signature(conn)
      result = yield
      changed = Attach.changed_tables(conn, before)
      if changed.any?
        options = Declarations.lists if options.empty?
        replicated = [ Schema::MEMBERSHIP, Schema::JOBS ] + Attach.candidates(conn, schemas: schemas, local: options[:local] || [])
        tables = replicated & changed
        attach_tables!(conn, tables, replicated: replicated, **options.except(:local)) if tables.any?
      end
      result
    end

    # Each migration attaches the tables it changed in its own transaction
    # (migrating): prepended to ActiveRecord::Migration by the Railtie when
    # replication is on. A migration without one (disable_ddl_transaction!)
    # attaches them right after; db:migrate's attach still follows.
    module Migrating
      def exec_migration(conn, direction)
        VueScaffold::Replication.migrating(conn) { super }
      end
    end

    # attach_all!'s work for the tables given (migrating: those a migration
    # changed, among all those replicated: what they may reference)
    def attach_tables!(conn, tables, replicated: tables, local_columns: {}, unique_opt_out: {}, column_groups: {}, jsonb_whole: {}, quiet_columns: {}, quiet_when_set: {})
      jsonb_whole = jsonb_whole.merge(Schema::JOBS => [ 'data' ]) # a serialized job is one value
      if (refs = Attach.local_references(conn, tables, replicated)).any?
        raise ArgumentError, 'replicated tables referencing tables that are not replicated (their rows would point at different things on each node): ' +
                             refs.map { |t, p| "#{t} -> #{p}" }.join(', ')
      end
      Attach.follow_table_renames!(conn, tables) # (before any is registered by name)
      tables.each { |table| Attach.add_column!(conn, table) } # parents' first: triggers read them
      tables.each do |table|
        # membership's unique origin numbers aren't claimed (a node registers through one seed)
        opt_out = table == Schema::MEMBERSHIP ? :all : unique_opt_out.fetch(table, [])
        Attach.attach!(conn, table, local_columns: local_columns.fetch(table, []), dispatch: false, unique_opt_out: opt_out,
                                    column_groups: column_groups.fetch(table, []), jsonb_whole: jsonb_whole.fetch(table, []),
                                    quiet_columns: quiet_columns.fetch(table, []), quiet_when_set: quiet_when_set.fetch(table, []))
      end
      Attach.dispatch!(conn)
      if (keys = Attach.unindexed_foreign_keys(conn)).any?
        message = "vue_scaffold replication: foreign key(s) without an index: #{Attach.describe_foreign_keys(keys)}. " \
                  'Each delete of a parent row (here or applied from a peer) scans the whole child table: add an index on each.'
        Rails.logger&.warn(message) if defined?(Rails)
        Kernel.warn(message)
      end
    end
  end
end
