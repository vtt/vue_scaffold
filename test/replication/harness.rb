# Replication's test harness (§17): several databases on the test server, each
# a node, the first set up from scratch and the others made from copies of it
# (CREATE DATABASE ... TEMPLATE, a consistent copy), as an operator would.
module ReplicationHarness
  Node = Struct.new(:name, :db, :conninfo, :origin, :sql, keyword_init: true) do
    def rows(sql) = self.sql.select_rows(sql)
    def value(sql) = self.sql.select_value(sql)
    def exec(sql) = self.sql.execute(sql)
  end

  # the databases' names: PREFIX_a, PREFIX_b, ... (VS_REP_PREFIX: a soak
  # running beside the suite keeps databases of its own)
  PREFIX = (ENV['VS_REP_PREFIX'].presence || 'vs_rep').freeze

  APP_SQL = <<~SQL.freeze
    CREATE SCHEMA app;
    CREATE TABLE app.parents (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name text,
      n integer,
      body text,
      tags jsonb,
      child_count integer NOT NULL DEFAULT 0,
      updated_at timestamptz,
      prefs jsonb,                 -- merged by key (§9.3)
      starts_on integer,           -- a column group (§9.2), from the CHECK
      ends_on integer,
      CHECK (starts_on <= ends_on)
    );
    CREATE TABLE app.children (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      parent_id uuid NOT NULL REFERENCES app.parents ON DELETE CASCADE,
      name text
    );
    -- (as an app's: without it each parent's delete scans every child; the
    -- soak test's catch-ups grew slower with the table until one ran out of time)
    CREATE INDEX children_parent_id ON app.children (parent_id);
    CREATE TABLE app.accounts (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      login text NOT NULL,
      email text,
      note text
    );
    CREATE UNIQUE INDEX accounts_login ON app.accounts (lower(login));
    CREATE UNIQUE INDEX accounts_email ON app.accounts (email) WHERE email IS NOT NULL;
    -- an app's own triggers: a counter (a local column) and a timestamp
    CREATE FUNCTION app.count_children() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN UPDATE app.parents SET child_count = child_count + 1 WHERE id = NEW.parent_id;
      ELSE UPDATE app.parents SET child_count = child_count - 1 WHERE id = OLD.parent_id; END IF;
      RETURN NULL;
    END $$;
    CREATE TRIGGER count_children AFTER INSERT OR DELETE ON app.children FOR EACH ROW EXECUTE FUNCTION app.count_children();
    CREATE FUNCTION app.touch() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN NEW.updated_at := clock_timestamp(); RETURN NEW; END $$;
    CREATE TRIGGER a_touch BEFORE UPDATE ON app.parents FOR EACH ROW EXECUTE FUNCTION app.touch();
  SQL

  module_function

  def server
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    { host: config[:host], port: config[:port], user: config[:username], password: config[:password] }.compact
  end

  # on: a server's {host:, port:, user:} (the test server's when not given)
  def conninfo(db, on: server) = on.merge(dbname: db).map { |k, v| "#{k}=#{v.to_s.include?(' ') ? "'#{v}'" : v}" }.join(' ')

  def admin = (@admin ||= VueScaffold::Replication::Sql.connect(conninfo('postgres')))

  # a server's own connection (each its own: callers on several threads)
  def admin_on(on) = VueScaffold::Replication::Sql.connect(conninfo('postgres', on: on))

  def drop(db, on: nil)
    conn = on ? admin_on(on) : admin
    conn.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = #{conn.quote(db)} AND pid <> pg_backend_pid()")
    conn.execute("DROP DATABASE IF EXISTS #{db}")
  ensure
    conn.close if on && conn
  end

  # Nodes "a", "b", ... (databases vs_rep_a, ...): a is set up and initialized,
  # the others copied from it and joined through it; every node knows every other.
  # servers: {name => {host:, port:, user:}}, each node on a server of its own
  # (the soak's SOAK_CLUSTERS): copies made with pg_dump and pg_restore.
  # sql: more of the app's schema (the soak's own tables), replicated as APP_SQL's
  def build(count = 3, servers: nil, sql: nil)
    names = %w[a b c d e].first(count)
    on = ->(name) { servers ? servers.fetch(name) : server }
    names.each { |name| drop("#{PREFIX}_#{name}", on: servers && on.(name)) }
    create = lambda do |name, template = nil|
      conn = servers ? admin_on(on.(name)) : admin
      conn.execute("CREATE DATABASE #{PREFIX}_#{name}#{" TEMPLATE #{template}" if template}")
    ensure
      conn.close if servers && conn
    end
    create.('a')
    first = VueScaffold::Replication::Sql.connect(conninfo("#{PREFIX}_a", on: on.('a')))
    first.execute('CREATE EXTENSION IF NOT EXISTS pgcrypto') rescue nil
    first.execute(APP_SQL)
    first.execute(sql) if sql
    VueScaffold::Replication.install!(first)
    VueScaffold::Replication.attach_all!(first, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    VueScaffold::Replication::Node.init!(first, node: 'a', conninfo: conninfo("#{PREFIX}_a", on: on.('a')))
    first.close

    nodes = []
    if servers
      dump = File.join(Dir.tmpdir, "#{PREFIX}_a-#{Process.pid}.dump")
      system('pg_dump', '-Fc', *VueScaffold::Replication.copy_skip_data.map { |t| "--exclude-table-data=#{t}" }, '-f', dump, '-d', conninfo("#{PREFIX}_a", on: on.('a')), exception: true)
      names.drop(1).each do |name|
        create.(name)
        system('pg_restore', '--no-owner', '--exit-on-error', '-j', '4', '-d', conninfo("#{PREFIX}_#{name}", on: on.(name)), dump, exception: true)
      end
      File.delete(dump)
    else
      names.drop(1).each { |name| create.(name, "#{PREFIX}_a") }
    end
    seed = VueScaffold::Replication::Sql.connect(conninfo("#{PREFIX}_a", on: on.('a')))
    names.each do |name|
      info = conninfo("#{PREFIX}_#{name}", on: on.(name))
      sql = VueScaffold::Replication::Sql.connect(info)
      VueScaffold::Replication::Node.join!(sql, node: name, seed: seed, conninfo: info, connect: false) unless name == 'a'
      state = VueScaffold::Replication::Node.state(sql)
      nodes << Node.new(name: name, db: "#{PREFIX}_#{name}", conninfo: info, origin: state[:origin], sql: sql)
    end
    seed.close
    sync(nodes) # the membership the seed recorded reaches every node
    nodes
  end

  # A copy of node's database (as an operator's pg_dump/pg_restore would
  # make), as database vs_rep_<name>; not yet a node of its own.
  def copy(node, name)
    db = "#{PREFIX}_#{name}"
    drop(db)
    node.sql.close
    admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = #{admin.quote(node.db)} AND pid <> pg_backend_pid()")
    admin.execute("CREATE DATABASE #{db} TEMPLATE #{node.db}")
    node.sql = VueScaffold::Replication::Sql.connect(node.conninfo)
    Node.new(name: name, db: db, conninfo: conninfo(db), sql: VueScaffold::Replication::Sql.connect(conninfo(db)))
  end

  # Makes a copy a node, joining through seed.
  # (connect: false: membership agreement not checked, the tests' default:
  # nothing delivers a registration here but sync; poll: what does)
  def join(copy, seed, keep_seconds: nil, as: copy.name, connect: false, poll: nil, confirm: 30)
    seed_conn = VueScaffold::Replication::Sql.connect(seed.conninfo)
    state = VueScaffold::Replication::Node.join!(copy.sql, node: as, seed: seed_conn, conninfo: copy.conninfo, keep_seconds: keep_seconds,
                                                           connect: connect, poll: poll, confirm: confirm)
    copy.origin = state[:origin]
    copy
  ensure
    seed_conn&.close
  end

  def teardown(nodes)
    nodes.each { |node| node.sql.close }
    nodes.each { |node| drop(node.db) }
  end

  # Delivers from's changes to `to` (a fresh peer connection, as the replicator
  # would hold); returns the transactions sent.
  def deliver(from, to, **options)
    peer = VueScaffold::Replication::Sql.connect(to.conninfo)
    sender = VueScaffold::Replication::Sender.new(from.sql, peer, peer_origin: to.origin, **options)
    sender.hello!
    sender.deliver!
  ensure
    peer&.close
  end

  # Delivers between every pair until nothing moves.
  def sync(nodes)
    loop do
      moved = nodes.permutation(2).sum { |from, to| deliver(from, to) }
      break if moved.zero?
    end
  end

  # Each node's replicated data, comparable across nodes.
  def snapshot(node)
    {
      parents: node.rows('SELECT id, name, n, body, tags::text, updated_at, prefs::text, starts_on, ends_on, __vs_sync__::text FROM app.parents ORDER BY id'),
      children: node.rows('SELECT id, parent_id, name, __vs_sync__::text FROM app.children ORDER BY id'),
      accounts: node.rows('SELECT id, login, email, note, __vs_sync__::text FROM app.accounts ORDER BY id')
    }
  end
end
