# The audit trail, partitioned by month, so it can grow to many millions of
# rows and old months can be dropped at once (DETACH/DROP, no mass DELETE).
#
# Partitioned on id, the primary key. Ids are UUIDv7, which begin with their
# creation time, so a month is a range of ids. Audit ids are made in Ruby
# (SecureRandom.uuid_v7: Audit.generate, and Audit before create); the
# column's default makes UUIDv7 too, for rows inserted without one: uuidv7()
# on PostgreSQL 18+, the gem's admin.vs_uuidv7() before. (A UUIDv4 would land
# in the default partition.)
#
# A partition is created for the current month and MONTHS_AHEAD months after
# it (ensure!, run by the schema migration, once a day per process on the
# first request, and by `bin/rails vue_scaffold:audits:partitions`), plus a
# default partition for anything outside them. Lookups that do not name a
# time (by id, by record, the recycle bin) read every partition's indexes.
module VueScaffold::AuditPartitions
  module_function

  MONTHS_AHEAD = 3

  def connection = ::ActiveRecord::Base.connection
  def schema = VueScaffold::SCHEMA

  # UUIDv7 in SQL: built in on PostgreSQL 18+, the gem's function before
  def uuidv7_sql(conn = connection) = conn.database_version >= 180000 ? 'uuidv7()' : "#{schema}.vs_uuidv7()"

  # UUIDv7 for PostgreSQL before 18: Unix time in ms (48 bits), version 7,
  # random bits (the variant bits come from gen_random_uuid's).
  def create_uuidv7_function!(conn = connection, force: false)
    return if conn.database_version >= 180000 && !force
    conn.execute <<~SQL
      CREATE OR REPLACE FUNCTION #{schema}.vs_uuidv7(at timestamptz DEFAULT clock_timestamp()) RETURNS uuid AS $$
        SELECT encode(set_bit(set_bit(set_bit(set_bit(
          overlay(uuid_send(gen_random_uuid()) PLACING substring(int8send(floor(extract(epoch FROM at) * 1000)::bigint) FROM 3) FROM 1 FOR 6),
          52, 1), 53, 1), 54, 1), 55, 0), 'hex')::uuid
      $$ LANGUAGE sql VOLATILE
    SQL
  end

  # The partition key column of an existing partitioned table ('id'), or nil
  # when the table is not partitioned.
  def key(name = 'audits', conn = connection)
    conn.select_value(<<~SQL)
      SELECT a.attname FROM pg_partitioned_table p
      JOIN pg_class c ON c.oid = p.partrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = p.partattrs[0]
      WHERE n.nspname = #{conn.quote(schema)} AND c.relname = #{conn.quote(name)}
    SQL
  end

  # Creates the partitioned table, its indexes, the default partition and the
  # month partitions from `from` (default: this month) on. `name` exists for
  # tests; the app's table is 'audits'.
  def create_table!(conn = connection, name: 'audits', from: nil)
    table = "#{schema}.#{name}"
    create_uuidv7_function!(conn)
    conn.execute <<~SQL
      CREATE TABLE #{table} (
        id uuid NOT NULL DEFAULT #{uuidv7_sql(conn)},
        item_type character varying,
        item_id uuid,
        parent_id uuid,
        api character varying,
        event character varying NOT NULL,
        ip_address character varying,
        location character varying,
        message character varying,
        operator character varying,
        version integer,
        data jsonb NOT NULL DEFAULT '{}',
        meta jsonb,
        created_at timestamp(6) without time zone NOT NULL,
        updated_at timestamp(6) without time zone NOT NULL,
        CONSTRAINT #{name}_pkey PRIMARY KEY (id)
      ) PARTITION BY RANGE (id)
    SQL
    create_indexes!(conn, name)
    ensure!(conn, name: name, from: from)
  end

  # What audits are looked up by: a record's history and the authorization
  # (item_type, item_id, in time order); records deleted together (parent_id);
  # the Audits screen (updated_at; operator, ip_address, location: equals
  # searches and sorting); time ranges (created_at); the recycle bin and
  # deleted-record history (deleted and expunged entries only); API audits
  # (api set); and contains / begins with searches on operator and ip_address
  # (trigram).
  def create_indexes!(conn, name)
    table = "#{schema}.#{name}"
    conn.execute 'CREATE EXTENSION IF NOT EXISTS pg_trgm'
    { 'created_at' => 'created_at', 'ip_address' => 'ip_address', 'item_type_and_item_id_and_created_at' => 'item_type, item_id, created_at',
      'location' => 'location', 'operator' => 'operator', 'parent_id' => 'parent_id', 'updated_at' => 'updated_at' }.each do |suffix, columns|
      conn.execute "CREATE INDEX index_#{name}_on_#{suffix} ON #{table} (#{columns})"
    end
    conn.execute "CREATE INDEX index_#{name}_deleted_on_item_type_and_created_at ON #{table} (item_type, created_at) INCLUDE (item_id, parent_id) WHERE event IN ('deleted', 'expunged')"
    conn.execute "CREATE INDEX index_#{name}_on_api_and_created_at ON #{table} (api, created_at) WHERE api IS NOT NULL"
    %w[operator ip_address].each do |column|
      conn.execute "CREATE INDEX index_#{name}_on_#{column}_trgm ON #{table} USING gin (#{column} gin_trgm_ops)"
    end
  end

  # Creates the missing month partitions from `from` (default: this month)
  # to MONTHS_AHEAD months after this month, and the default partition.
  # Returns the names created.
  def ensure!(conn = connection, name: 'audits', from: nil)
    column = key(name, conn)
    return [] unless column
    existing = partitions(name, conn)
    created = []
    first = (from || Date.current).to_date.beginning_of_month
    last = Date.current.beginning_of_month >> MONTHS_AHEAD
    month = first
    while month <= last
      partition = "#{name}_#{month.strftime('%Y_%m')}"
      unless existing.include?(partition)
        conn.execute "CREATE TABLE IF NOT EXISTS #{schema}.#{partition} PARTITION OF #{schema}.#{name} FOR VALUES FROM (#{bound(column, month, conn)}) TO (#{bound(column, month >> 1, conn)})"
        created << partition
      end
      month >>= 1
    end
    unless existing.include?("#{name}_default")
      conn.execute "CREATE TABLE IF NOT EXISTS #{schema}.#{name}_default PARTITION OF #{schema}.#{name} DEFAULT"
      created << "#{name}_default"
    end
    created
  end

  # Once a day per process (from the request path): keeps months ahead, and
  # removes the months past the retention. A failure (another process
  # creating or removing the same partition) is logged only.
  def ensure_daily!
    return if @checked_on == Date.current
    @checked_on = Date.current
    ensure!
    prune!
  rescue ActiveRecord::ActiveRecordError => e
    VueScaffold.debug("audit partitions: #{e.message}")
  end

  # Months of trail kept: the audits_retention_months setting, at least
  # VueScaffold.config.audits_minimum_retention_months; nil: everything (0).
  def retention_months
    months = VueScaffold::Configuration.int('audits_retention_months', 0)
    return nil unless months.positive?
    [ months, VueScaffold.config.audits_minimum_retention_months.to_i ].max
  end

  # The removal, in the trail itself for users to see: a 'retention' entry
  # in the history of the audits_retention_months setting, by the system
  # (no operator, no address: shown as System), in this month's partition
  # (never one a removal takes).
  def record_removal(month, entries, months)
    setting = VueScaffold::Configuration.unscoped.find_by(name: 'audits_retention_months')
    return unless setting
    VueScaffold::Audit.set(operator: nil, user_id: nil, user_login: nil, ip_address: nil, api: nil, message: nil) do
      VueScaffold::Audit.generate(event: 'retention', item_type: setting.class.name, item_id: setting.id, message: 'retention_removed',
                                  meta: { 'month' => month.strftime('%Y-%m'), 'entries' => entries, 'months' => months })
    end
  end

  # Removes (DETACH, then DROP) the month partitions whose every entry is
  # older than the retention: a month goes once its last day is that many
  # months past, so each entry is kept at least that long. Each removal is
  # logged. Returns the names removed.
  def prune!(conn = connection, name: 'audits')
    months = retention_months
    return [] unless months && key(name, conn)
    cutoff = Date.current << months
    partitions(name, conn).filter_map do |partition|
      match = partition.match(/\A#{name}_(\d{4})_(\d{2})\z/) or next # (the default partition stays)
      month = Date.new(match[1].to_i, match[2].to_i, 1)
      next unless (month >> 1) <= cutoff
      entries = conn.select_value("SELECT count(*) FROM #{schema}.#{partition}").to_i
      conn.execute "ALTER TABLE #{schema}.#{name} DETACH PARTITION #{schema}.#{partition}"
      conn.execute "DROP TABLE IF EXISTS #{schema}.#{partition}"
      VueScaffold.config.logger&.warn("vue_scaffold: removed audit partition #{schema}.#{partition} (#{entries} entries; audits_retention_months: #{months})")
      record_removal(month, entries, months) if name == 'audits'
      partition
    end
  end

  def partitions(name = 'audits', conn = connection)
    conn.select_values(<<~SQL)
      SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
      WHERE i.inhparent = #{conn.quote("#{schema}.#{name}")}::regclass ORDER BY 1
    SQL
  end

  # The lower bound of a month: the smallest UUIDv7 of its first millisecond
  # (48-bit Unix time in ms, then zeros).
  def bound(column, month, conn)
    time = Time.utc(month.year, month.month, 1)
    raise ArgumentError, "audits are partitioned on id, not #{column}" unless column == 'id'
    hex = (time.to_i * 1000).to_s(16).rjust(12, '0')
    conn.quote("#{hex[0, 8]}-#{hex[8, 4]}-0000-0000-000000000000")
  end
end
