# The database side of replication (docs/design/replication.md): the gem's
# local tables, the clock, commit stamping, and the functions a peer may call.
# Installed into an app's database by Replication.install! (idempotent: every
# function is CREATE OR REPLACE, every table IF NOT EXISTS).
module VueScaffold
  module Replication
    module Schema
      module_function

      # 2025-01-01 in Unix milliseconds: versions count from there (§5).
      EPOCH_MS = 1_735_689_600_000
      # The node's wall clock: clock_timestamp(), moved by vs.clock_offset_ms
      # when that's set. Only for tests of clock drift (the soak's skew
      # profile): ALTER DATABASE ... SET vs.clock_offset_ms = '-8000' puts a
      # node's clock 8 s behind, as a broken time service would.
      CLOCK = "(clock_timestamp() + coalesce(nullif(current_setting('vs.clock_offset_ms', true), ''), '0')::bigint * interval '1 millisecond')"
      # A changed value this large (bytes, as stored) isn't copied into the
      # log; it's read from the row when sent (§6.2).
      LARGE = 2048
      # Commits that logged changes take this advisory lock to stamp their seq.
      STAMP_LOCK = 7_337_001
      # vs_apply takes this advisory lock: one batch applied at a time.
      APPLY_LOCK = 7_337_002

      # What a peer may call (§7.1); every other replication function is the
      # app's own (not callable by PUBLIC).
      PEER_FUNCTIONS = [ 'vs_hello(uuid, smallint, bigint)', 'vs_apply(uuid, jsonb, bytea[])', 'vs_register(text, text)',
                         'vs_membership()', 'vs_unregister(uuid)',
                         'vs_claim_grant(text, text, jsonb, uuid, smallint, bigint)', 'vs_claim_withdraw(text, jsonb, uuid)',
                         'vs_claim_release(text, jsonb, uuid, smallint)',
                         'vs_record_exists(text, uuid)', 'vs_check_columns(uuid, text)', 'vs_check_buckets(uuid, text, text[], integer)',
                         'vs_check_rows(uuid, text, text[], integer, text[], uuid[])', 'vs_table_settings()', 'vs_vote(uuid)', 'vs_alert_keys()' ].freeze
      MEMBERSHIP = "#{SCHEMA}.vs_nodes".freeze
      JOBS = "#{SCHEMA}.vs_jobs".freeze
      JOB_CLAIMS = 'vs_jobs'.freeze  # the claims' index name for any-node jobs (§14.3)
      # the role peers log in as (config.replication_role, 'vs_peer' by default)
      def self.peer_role = VueScaffold.config.replication_role

      def install!(conn)
        conn.execute(tables_sql)
        conn.execute(functions_sql)
        Attach.dispatch!(conn) # the table dispatchers, for the tables attached so far
        conn.execute(privileges_sql)
      end

      def privileges_sql
        own = %w[vs_table_now(text) vs_index_now(text) vs_retable(jsonb) vs_rekey(jsonb,jsonb) vs_clock() vs_now() vs_next(bigint,smallint) vs_sync_max(jsonb) vs_version_of(jsonb,bigint) vs_tx() vs_positions_json() vs_delete_row(text,uuid)
                 vs_apply_change(text,smallint,uuid,"char",bigint,bigint,jsonb) vs_blob_value(text,text,bytea)
                 vs_resolve(jsonb,bytea[]) vs_misfit(jsonb) vs_check_identity() vs_same_database() vs_settle_unique(text,smallint,uuid,"char",bigint,bigint,text,jsonb) vs_apply_one(smallint,bigint,xid8,jsonb) vs_complete(smallint,bigint,xid8,timestamptz,integer,boolean) vs_staging_json() vs_check_table(uuid,text) vs_check_exclude(regclass,text[]) vs_log_settled(smallint,uuid,bigint,bigint,jsonb) vs_table_name(oid)] + PEER_FUNCTIONS
        role = Schema.peer_role
        <<~SQL
          #{own.map { |f| "REVOKE ALL ON FUNCTION #{SCHEMA}.#{f} FROM PUBLIC;" }.join("\n")}
          DO $$ BEGIN
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{role}') THEN
              EXECUTE 'GRANT USAGE ON SCHEMA #{SCHEMA} TO #{role}';
              #{PEER_FUNCTIONS.map { |f| "EXECUTE 'GRANT EXECUTE ON FUNCTION #{SCHEMA}.#{f} TO #{role}';" }.join("\n          ")}
            END IF;
          END $$;
        SQL
      end

      # The role peers log in as (§3.2): no table access, only PEER_FUNCTIONS
      # (granted in each database by install!). Needs a user that may create
      # roles; otherwise role_sql is what an administrator runs.
      def create_role!(conn, password:) = conn.execute(role_sql(conn, password))

      def role_sql(conn, password, role: Schema.peer_role) = <<~SQL
        DO $$ BEGIN
          IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{role}') THEN
            CREATE ROLE #{role} LOGIN;
          END IF;
        END $$;
        ALTER ROLE #{role} LOGIN PASSWORD #{conn.quote(password)};
      SQL

      def tables_sql = <<~SQL
        CREATE SCHEMA IF NOT EXISTS #{SCHEMA};
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_state (
          singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
          epoch uuid NOT NULL,
          node text NOT NULL,
          origin smallint NOT NULL,
          state text NOT NULL DEFAULT 'active',      -- active | joining | stopped
          reason text,
          system_identifier bigint,
          timeline integer
        );
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS db_oid oid;
        -- the highest vs_tables number given: a dropped table's row pruned, its
        -- number is never given again (§13)
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS last_table_num smallint;   -- this database's own (§12.3: a dump restored in its place has another)
        -- catching up (§15): how far behind the peers it reached this node is,
        -- when the replicator last looked, and since when it's been catching up
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS behind bigint;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS behind_at timestamptz;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS catching_up_since timestamptz;
        -- the clock's floor (§5.2): how far the furthest-ahead peer's clock
        -- was last measured ahead of this node's (ms; 0 under 100 ms or none
        -- ahead): versions are stamped no earlier than that peer's clock
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS clock_lead_ms integer NOT NULL DEFAULT 0;
        -- routing (replication-routing.md): this node's routing settings as
        -- "mode:digest" (§3.1), its vote (the primary's origin, §3.2) and since
        -- when, when a peer last read it (§5.2), withdrawn: answering no vote
        -- until a lease after that last read, before changing it; until when
        -- it's exclusive (§5.1, this database's clock), since when it isn't,
        -- and since when the peers it reaches back other primaries (§7)
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS routing text;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS vote smallint;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS vote_since timestamptz;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS vote_read_at timestamptz;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS vote_withdrawn_at timestamptz;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS exclusive_until timestamptz;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS not_exclusive_since timestamptz;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS disagree_since timestamptz;
        ALTER TABLE #{SCHEMA}.vs_state ADD COLUMN IF NOT EXISTS routed_at timestamptz;
        -- membership (§3.1): replicated like the app's tables
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_nodes (
          id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
          origin smallint NOT NULL UNIQUE,
          node text NOT NULL,
          conninfo text,
          state text NOT NULL DEFAULT 'active',      -- active | gone
          created_at timestamptz NOT NULL DEFAULT now()
        );
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_tables (
          num smallint PRIMARY KEY,
          name text NOT NULL UNIQUE,
          local_columns text[] NOT NULL DEFAULT '{}',
          fk_guard boolean NOT NULL DEFAULT true    -- has foreign keys the parent check (§9.5) doesn't cover
        );
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS fk_guard boolean NOT NULL DEFAULT true;
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS unique_opt_out text[] NOT NULL DEFAULT '{}';  -- settled after the fact (§10)
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS claimed boolean NOT NULL DEFAULT false;       -- has unique indexes claimed
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS unique_guard boolean NOT NULL DEFAULT false;  -- has unique indexes at all
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS groups jsonb NOT NULL DEFAULT '[]';            -- column groups (§9.2)
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS merge_columns text[] NOT NULL DEFAULT '{}';    -- jsonb merged by key (§9.3)
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS quiet_columns text[] NOT NULL DEFAULT '{}';    -- differing alone: no conflict (§9.7)
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS quiet_when_set text[] NOT NULL DEFAULT '{}';   -- the same, while both sides have a value
        -- columns renamed (§13): the table's column names by number at the
        -- last attach (a number under a new name since: renamed), and the old
        -- names still arriving from nodes not migrated yet, to the new (old => new)
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS attnames jsonb;
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS renamed jsonb NOT NULL DEFAULT '{}';
        -- column types changed (§13): the table's column types by number at the
        -- last attach (another since: the values logged before it, taken from
        -- the row when sent, as large values are)
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS atttypes jsonb;
        -- the database attnames and atttypes were taken in (system identifier
        -- and the database's oid): a copy restored elsewhere numbers a table's
        -- columns anew (its dropped ones left out), so a copy's are first
        -- renumbered by name (found by the soak: a node copied after a column
        -- was dropped took every later column for renamed, and moved each
        -- row's versions to the wrong one); NULL: taken here (before this)
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS atts_db text;
        -- tables renamed (§13): the names this table had (changes and claims
        -- still naming one: this table), its unique indexes by what they
        -- index at the last attach (an index under a new name since: renamed,
        -- as rename_table renames them), and their old names to the new
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS old_names text[] NOT NULL DEFAULT '{}';
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS index_sigs jsonb;
        ALTER TABLE #{SCHEMA}.vs_tables ADD COLUMN IF NOT EXISTS renamed_indexes jsonb NOT NULL DEFAULT '{}';
        -- claims granted here (§10): a unique value promised to a record, until
        -- the record's row arrives (or the claim is withdrawn)
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_claims (
          idx text NOT NULL,
          key text NOT NULL,
          record_id uuid NOT NULL,
          tbl text NOT NULL,
          node smallint NOT NULL,
          clock bigint,
          created_at timestamptz NOT NULL DEFAULT now(),
          PRIMARY KEY (idx, key)
        );
        CREATE INDEX IF NOT EXISTS vs_claims_record ON #{SCHEMA}.vs_claims (record_id);
        CREATE SEQUENCE IF NOT EXISTS #{SCHEMA}.vs_seq;
        CREATE SEQUENCE IF NOT EXISTS #{SCHEMA}.vs_n;
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_transactions (
          origin smallint NOT NULL,
          xid xid8 NOT NULL,
          seq bigint,                                -- stamped at commit (own) or the origin's (received)
          at timestamptz,
          size integer,                              -- its changes
          splittable boolean NOT NULL DEFAULT false, -- may be applied in parts (§7.4)
          PRIMARY KEY (origin, xid)
        );
        CREATE UNIQUE INDEX IF NOT EXISTS vs_transactions_seq ON #{SCHEMA}.vs_transactions (origin, seq);
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_changes (
          origin smallint NOT NULL,
          xid xid8 NOT NULL,
          n bigint NOT NULL,
          tbl smallint NOT NULL,
          id uuid NOT NULL,
          op "char" NOT NULL,
          v bigint NOT NULL,
          b bigint,                                  -- the row's insert version (its incarnation) when written
          cols int2[],
          vals jsonb,
          k integer,                                 -- (relayed) its place in its origin's transaction; NULL: its order here
          PRIMARY KEY (origin, xid, n)
        );
        -- a large transaction's parts are counted in its origin's places, the
        -- same on every node (§7.4): a sender leaves out a change whose row is
        -- gone since, so a relaying node's copy holds fewer, and counted in its
        -- own log a part's position meant other changes there (found by the
        -- soak: 68 rows of one never arrived where a relaying node took over)
        ALTER TABLE #{SCHEMA}.vs_changes ADD COLUMN IF NOT EXISTS k integer;
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_positions (
          origin smallint PRIMARY KEY,
          seq bigint NOT NULL
        );
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_peer_positions (
          peer smallint NOT NULL,
          origin smallint NOT NULL,
          seq bigint NOT NULL,
          updated_at timestamptz NOT NULL DEFAULT now(),
          PRIMARY KEY (peer, origin)
        );
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_tombstones (
          tbl smallint NOT NULL,
          id uuid NOT NULL,
          life bigint NOT NULL,                      -- the life deleted (its insert version), and every earlier one
          v bigint NOT NULL,                         -- the delete's version
          PRIMARY KEY (tbl, id)
        );
        -- dropping tombstones (§9.4): when it was written here, in which
        -- transaction (the origin's seq: applied, the batch's; this node's,
        -- stamped at commit), when every node was seen to have that, and each
        -- node's head then (what it may have written before it had the delete)
        ALTER TABLE #{SCHEMA}.vs_tombstones ADD COLUMN IF NOT EXISTS at timestamptz;
        ALTER TABLE #{SCHEMA}.vs_tombstones ADD COLUMN IF NOT EXISTS xid xid8;
        ALTER TABLE #{SCHEMA}.vs_tombstones ADD COLUMN IF NOT EXISTS seq_origin smallint;
        ALTER TABLE #{SCHEMA}.vs_tombstones ADD COLUMN IF NOT EXISTS seq bigint;
        ALTER TABLE #{SCHEMA}.vs_tombstones ADD COLUMN IF NOT EXISTS acked_at timestamptz;
        ALTER TABLE #{SCHEMA}.vs_tombstones ADD COLUMN IF NOT EXISTS fence jsonb;
        CREATE INDEX IF NOT EXISTS vs_tombstones_unstamped ON #{SCHEMA}.vs_tombstones (xid) WHERE seq IS NULL;
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_held (
          hid bigserial PRIMARY KEY,
          origin smallint NOT NULL,
          seq bigint NOT NULL,
          tbl text NOT NULL,
          id uuid NOT NULL,
          op "char" NOT NULL,
          v bigint NOT NULL,
          b bigint,
          vals jsonb,
          reason text,
          created_at timestamptz NOT NULL DEFAULT now()
        );
        -- a large transaction arriving in parts (§7.4): how far it has come, and
        -- (all-or-nothing) its changes until the last part
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_staging (
          origin smallint NOT NULL,
          seq bigint NOT NULL,
          xid xid8 NOT NULL,
          at timestamptz,
          total integer NOT NULL,
          received integer NOT NULL DEFAULT 0,
          splittable boolean NOT NULL,
          PRIMARY KEY (origin, seq)
        );
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_staged (
          origin smallint NOT NULL,
          seq bigint NOT NULL,
          k integer NOT NULL,
          change jsonb NOT NULL,
          PRIMARY KEY (origin, seq, k)
        );
        -- replicated jobs (§14): replicated like the app's tables
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_jobs (
          id uuid PRIMARY KEY,
          job_class text NOT NULL,
          data jsonb NOT NULL,                       -- the serialized job (ActiveJob)
          kind text NOT NULL,                        -- owner | any
          owner text,                                -- owner jobs: the node that runs them
          state text NOT NULL DEFAULT 'pending',     -- pending | running | done | failed
          node text,                                 -- where it runs or ran
          scheduled_at timestamptz,
          attempts integer NOT NULL DEFAULT 0,
          error text,
          created_at timestamptz NOT NULL DEFAULT now(),
          started_at timestamptz,
          finished_at timestamptz
        );
        CREATE INDEX IF NOT EXISTS vs_jobs_pending ON #{SCHEMA}.vs_jobs (scheduled_at) WHERE state = 'pending';

        -- how far pruning went, per origin (§7.6): this node's log of origin
        -- holds every transaction after seq. A peer behind it can't be sent
        -- origin's transactions from here: the next ones it would get skip
        -- what was pruned (the sender refuses; vs_apply's 'after' too)
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_pruned (
          origin smallint PRIMARY KEY,
          seq bigint NOT NULL
        );

        -- each peer as this node's replicator last found it (§15): when it last
        -- answered, and the error since when it hasn't
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_peer_status (
          peer smallint PRIMARY KEY,
          contacted_at timestamptz,
          error text,
          error_at timestamptz,
          error_since timestamptz
        );
        -- alerts (§15): what's wrong now, and what was; emailed when they start,
        -- daily while they last, and when they clear
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_alerts (
          id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
          key text NOT NULL,
          message text NOT NULL,
          since timestamptz NOT NULL DEFAULT now(),
          notified_at timestamptz,
          cleared_at timestamptz
        );
        CREATE UNIQUE INDEX IF NOT EXISTS vs_alerts_active ON #{SCHEMA}.vs_alerts (key) WHERE cleared_at IS NULL;
        -- consistency checks (§15): this node's tables compared with a peer's
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_checks (
          id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
          peer text NOT NULL,
          state text NOT NULL DEFAULT 'running',   -- running | ok | mismatch | unsettled | unreachable | failed
          tables integer NOT NULL DEFAULT 0,
          rows bigint NOT NULL DEFAULT 0,
          mismatches integer NOT NULL DEFAULT 0,
          busy integer NOT NULL DEFAULT 0,         -- rows changing while checked: next time
          detail jsonb NOT NULL DEFAULT '[]',      -- [{table, id, kind, columns}], the first 100
          error text,
          started_at timestamptz NOT NULL DEFAULT now(),
          finished_at timestamptz
        );
        -- the replicated tables' settings that differ from the peer's (the app's
        -- declarations as attached: vs_local_table, vs_local_columns, vs_unique_after_the_fact, ...)
        ALTER TABLE #{SCHEMA}.vs_checks ADD COLUMN IF NOT EXISTS settings jsonb NOT NULL DEFAULT '[]';
        -- writes refused for a unique value not claimed (VS001, §10), by table and
        -- index: kept by the app's processes (Refusals), alerted on (§15)
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_refusals (
          tbl text NOT NULL,
          idx text NOT NULL,
          refusals bigint NOT NULL DEFAULT 0,      -- since first_at
          first_at timestamptz NOT NULL DEFAULT now(),
          last_at timestamptz NOT NULL DEFAULT now(),
          source text,                             -- the app's line that wrote it (the last one)
          key text,                                -- the value refused (the last one)
          PRIMARY KEY (tbl, idx)
        );

        -- how far the app's hooks have seen applied changes, per origin (§9.8)
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_hook_positions (
          origin smallint PRIMARY KEY,
          seq bigint NOT NULL
        );
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_conflicts (
          id uuid PRIMARY KEY DEFAULT gen_random_uuid(),  -- (the status page's: a uuid key)
          cid bigserial UNIQUE,                           -- their order
          kind text NOT NULL,
          tbl text,
          record_id uuid,                                 -- the record in conflict
          detail jsonb,
          reported boolean NOT NULL DEFAULT false,   -- written to the record's audit trail (§9.7)
          created_at timestamptz NOT NULL DEFAULT now()
        );
        ALTER TABLE #{SCHEMA}.vs_conflicts ADD COLUMN IF NOT EXISTS reported boolean NOT NULL DEFAULT false;
        -- a conflict decided by clocks found apart after the split it came from (§5.4)
        ALTER TABLE #{SCHEMA}.vs_conflicts ADD COLUMN IF NOT EXISTS clock_note text;

        -- each peer's clock as this node's replicator measures it (§5.3): its
        -- offset from this node's (ms, positive: the peer's ahead), within half the round trip
        ALTER TABLE #{SCHEMA}.vs_peer_status ADD COLUMN IF NOT EXISTS clock_offset_ms integer;
        ALTER TABLE #{SCHEMA}.vs_peer_status ADD COLUMN IF NOT EXISTS clock_rtt_ms integer;
        ALTER TABLE #{SCHEMA}.vs_peer_status ADD COLUMN IF NOT EXISTS clock_at timestamptz;
        -- each peer's vote as this node last read it (routing §5.2): the
        -- primary it backs, whether it's fit to be one, its routing settings,
        -- and when it answered
        ALTER TABLE #{SCHEMA}.vs_peer_status ADD COLUMN IF NOT EXISTS vote smallint;
        ALTER TABLE #{SCHEMA}.vs_peer_status ADD COLUMN IF NOT EXISTS vote_eligible boolean;
        ALTER TABLE #{SCHEMA}.vs_peer_status ADD COLUMN IF NOT EXISTS vote_routing text;
        ALTER TABLE #{SCHEMA}.vs_peer_status ADD COLUMN IF NOT EXISTS vote_at timestamptz;
        -- the time service here, every minute while a peer is cut off (§5.4)
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_clock_log (
          id bigserial PRIMARY KEY,
          at timestamptz NOT NULL DEFAULT now(),
          synchronised boolean,            -- NULL: no time service found to ask
          source text,                     -- what it follows
          service_offset_ms double precision, -- its own estimate of how far off it is (chrony's)
          db_offset_ms integer             -- the database's clock (what stamps versions) minus the replicator host's
        );
        -- clocks found apart on reconnecting after a split (§5.4)
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_clock_events (
          id bigserial PRIMARY KEY,
          peer smallint NOT NULL,
          split_from timestamptz NOT NULL,  -- the peer's last answer before
          reconnected_at timestamptz NOT NULL DEFAULT now(),
          offset_ms integer NOT NULL,       -- the peer's clock minus this node's
          service text                      -- this node's time service during the split
        );
      SQL

      def functions_sql = <<~SQL
        -- A table's name as vs_tables holds it (schema.table), from the
        -- catalogs: regclass::text leaves out the schema of a table the
        -- search path finds (the replication functions run with admin on it:
        -- admin's tables came out unqualified, matching no vs_tables row).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_table_name(p_rel oid) RETURNS text LANGUAGE sql STABLE AS $$
          SELECT n.nspname || '.' || c.relname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = p_rel
        $$;

        -- This node's own clock, packed as a version: what a peer measures
        -- (vs_hello), never moved by the floor (measured with it, each node
        -- would follow the others' following, creeping ahead by the error).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_clock() RETURNS bigint LANGUAGE sql VOLATILE AS $$
          SELECT ((floor(extract(epoch FROM #{CLOCK}) * 1000)::bigint - #{EPOCH_MS}) << 20)
        $$;
        -- The clock (§5): (ms since 2025, counter, origin) packed in a bigint:
        -- this node's clock, or the furthest-ahead peer's as last measured
        -- (vs_state.clock_lead_ms, §5.2), so a write here never stamps
        -- earlier than a write that peer made before it was measured.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_now() RETURNS bigint LANGUAGE sql VOLATILE AS $$
          SELECT ((floor(extract(epoch FROM #{CLOCK}) * 1000)::bigint + coalesce((SELECT clock_lead_ms FROM #{SCHEMA}.vs_state), 0) - #{EPOCH_MS}) << 20)
        $$;
        -- The version of a write after `prev` (a row's newest version, or a
        -- tombstone's): later than both the clock and prev.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_next(prev bigint, o smallint) RETURNS bigint LANGUAGE sql VOLATILE AS $$
          SELECT greatest(#{SCHEMA}.vs_now(), ((coalesce(prev, 0) >> 10) + 1) << 10) | o
        $$;
        -- A column's version: a number, or (a merged jsonb column) the newest of its keys'.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_version_of(v jsonb, dflt bigint) RETURNS bigint LANGUAGE sql IMMUTABLE AS $$
          SELECT CASE jsonb_typeof(v)
            WHEN 'number' THEN (v #>> '{}')::bigint
            WHEN 'object' THEN greatest((SELECT max((x.value #>> '{}')::bigint) FROM jsonb_each(v) x), dflt)
            ELSE dflt END
        $$;
        -- A row's newest version (a merged jsonb column's versions are an object, §9.3).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_sync_max(s jsonb) RETURNS bigint LANGUAGE sql IMMUTABLE AS $$
          SELECT max(#{SCHEMA}.vs_version_of(value, 0)) FROM jsonb_each(coalesce(s, '{}'))
        $$;

        -- The first logged write of a transaction: this node's origin, the
        -- transaction's row (stamped at commit); refused while not writable.
        -- NULL when replication isn't set up (capture does nothing).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_tx() RETURNS smallint LANGUAGE plpgsql AS $$
        DECLARE
          o text := current_setting('vs.tx_origin', true);
          st #{SCHEMA}.vs_state;
        BEGIN
          IF o IS NOT NULL AND o <> '' THEN RETURN o::smallint; END IF;
          -- migrations run with capture off: each node runs its own (§13)
          IF current_setting('vs.capture', true) = 'off' THEN RETURN NULL; END IF;
          -- a hook for applied changes runs on every node: a replicated write
          -- from it would be made once per node (§9.9)
          IF current_setting('vs.hook', true) = 'on' THEN
            RAISE EXCEPTION 'a replication hook writes node-local data only' USING ERRCODE = 'VS004';
          END IF;
          SELECT * INTO st FROM #{SCHEMA}.vs_state;
          IF NOT FOUND THEN RETURN NULL; END IF;
          IF st.state <> 'active' THEN
            RAISE EXCEPTION 'this node does not accept writes (%): %', st.state, coalesce(st.reason, '') USING ERRCODE = 'VS503';
          END IF;
          -- a dump restored in this database's place (§12.3): writing would reuse
          -- the node's transaction numbers, and a peer that lags behind the
          -- backup would take them (the replicator's check then stops the node)
          IF st.db_oid IS DISTINCT FROM (SELECT oid FROM pg_database WHERE datname = current_database()) AND st.db_oid IS NOT NULL THEN
            RAISE EXCEPTION 'this node does not accept writes: this database is not the one the node was made in (restored from a dump?): copy a live node and rejoin, or confirm it lost nothing' USING ERRCODE = 'VS503';
          END IF;
          INSERT INTO #{SCHEMA}.vs_transactions (origin, xid) VALUES (st.origin, pg_current_xact_id());
          PERFORM set_config('vs.tx_origin', st.origin::text, true);
          -- a cluster of one needs no claims (§10)
          PERFORM set_config('vs.alone', CASE WHEN EXISTS (SELECT 1 FROM #{SCHEMA}.vs_nodes WHERE origin <> st.origin AND state = 'active') THEN 'off' ELSE 'on' END, true);
          RETURN st.origin;
        END $$;

        -- Commit order without gaps (§6.3): seq taken under a lock held to the
        -- end of the commit.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_stamp() RETURNS trigger LANGUAGE plpgsql AS $$
        DECLARE s bigint;
        BEGIN
          PERFORM pg_advisory_xact_lock(#{STAMP_LOCK});
          UPDATE #{SCHEMA}.vs_transactions SET seq = nextval('#{SCHEMA}.vs_seq'), at = #{CLOCK},
              size = (SELECT count(*) FROM #{SCHEMA}.vs_changes c WHERE c.origin = NEW.origin AND c.xid = NEW.xid),
              splittable = coalesce(current_setting('vs.splittable', true), '') = 'on'
            WHERE origin = NEW.origin AND xid = NEW.xid AND seq IS NULL
            RETURNING seq INTO s;
          -- this transaction's deletes: their tombstones learn its seq (§9.4)
          UPDATE #{SCHEMA}.vs_tombstones SET seq_origin = NEW.origin, seq = s WHERE xid = NEW.xid AND seq IS NULL AND s IS NOT NULL;
          PERFORM pg_notify('vs_committed', NEW.origin::text);
          RETURN NULL;
        END $$;
        DROP TRIGGER IF EXISTS vs_stamp ON #{SCHEMA}.vs_transactions;
        CREATE CONSTRAINT TRIGGER vs_stamp AFTER INSERT ON #{SCHEMA}.vs_transactions
          DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.seq IS NULL)
          EXECUTE FUNCTION #{SCHEMA}.vs_stamp();

        -- A tombstone written or renewed (a later delete, §9.4): when, and in
        -- which transaction: a peer's being applied (vs.apply_origin and
        -- vs.apply_seq, set by vs_apply), or this node's own (its seq at
        -- commit, vs_stamp); what was known of it before starts over. Its
        -- writers (the capture triggers, the apply, settled values) set none of it.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_tombstone_stamp() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF TG_OP = 'UPDATE' AND NEW.v = OLD.v AND NEW.life = OLD.life THEN RETURN NEW; END IF;
          NEW.at := now();
          NEW.xid := pg_current_xact_id();
          NEW.seq_origin := nullif(current_setting('vs.apply_origin', true), '')::smallint;
          NEW.seq := nullif(current_setting('vs.apply_seq', true), '')::bigint;
          NEW.acked_at := NULL;
          NEW.fence := NULL;
          RETURN NEW;
        END $$;
        DROP TRIGGER IF EXISTS vs_tombstone_stamp ON #{SCHEMA}.vs_tombstones;
        CREATE TRIGGER vs_tombstone_stamp BEFORE INSERT OR UPDATE ON #{SCHEMA}.vs_tombstones
          FOR EACH ROW EXECUTE FUNCTION #{SCHEMA}.vs_tombstone_stamp();

        -- This node's positions as jsonb {origin: seq}.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_positions_json() RETURNS jsonb LANGUAGE sql STABLE AS $$
          SELECT coalesce(jsonb_object_agg(origin::text, seq), '{}') FROM #{SCHEMA}.vs_positions
        $$;
        -- Large transactions part-way here: {origin: {seq, received}}.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_staging_json() RETURNS jsonb LANGUAGE sql STABLE AS $$
          SELECT coalesce(jsonb_object_agg(origin::text, jsonb_build_object('seq', seq, 'received', received)), '{}') FROM #{SCHEMA}.vs_staging
        $$;

        -- What a peer learns on (re)connecting (§7.3). p_head: the caller's own
        -- latest transaction; holding more of its origin than that means the
        -- caller's database was restored from a backup (§12.3).
        DROP FUNCTION IF EXISTS #{SCHEMA}.vs_hello(uuid, smallint);
        -- Is this the database the node was made in (§12.3)? Not when it's a
        -- copy of a node not joined yet (restored at a lost node's address,
        -- the address still an active member), nor a dump restored in place:
        -- it neither answers nor takes changes as that node (found by the soak
        -- test: a copy not yet joined took a peer's batches and logged a
        -- settled delete as the node it was copied from, a number that node
        -- had used; skipped by every other node, for good).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_same_database() RETURNS boolean
        LANGUAGE sql STABLE SET search_path = #{SCHEMA}, pg_catalog AS $$
          SELECT st.system_identifier IS NOT DISTINCT FROM (SELECT system_identifier FROM pg_control_system())
             AND st.timeline IS NOT DISTINCT FROM (SELECT timeline_id FROM pg_control_checkpoint())
             AND (st.db_oid IS NULL OR st.db_oid = (SELECT oid FROM pg_database WHERE datname = current_database()))
          FROM vs_state st;
        $$;

        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_hello(p_epoch uuid, p_origin smallint, p_head bigint) RETURNS jsonb
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE st vs_state; status text;
        BEGIN
          SELECT * INTO st FROM vs_state;
          IF NOT FOUND THEN RETURN jsonb_build_object('status', 'uninitialized'); END IF;
          status := CASE
            WHEN st.epoch <> p_epoch THEN 'epoch'
            WHEN NOT vs_same_database() THEN 'copy'           -- not joined yet, or restored: nothing to it
            WHEN p_origin = st.origin THEN 'origin_conflict'   -- the caller's origin: a copy of it, or another node with it (§12.2)
            WHEN EXISTS (SELECT 1 FROM vs_nodes WHERE origin = p_origin AND state = 'gone') THEN 'gone'
            WHEN (SELECT seq FROM vs_positions WHERE origin = p_origin) > coalesce(p_head, 0) THEN 'restored'
            ELSE st.state END;
          RETURN jsonb_build_object(
            'status', status,
            'epoch', st.epoch, 'node', st.node, 'origin', st.origin,
            'positions', vs_positions_json(), 'staging', vs_staging_json(),
            'head', (SELECT max(seq) FROM vs_transactions WHERE origin = st.origin),
            'now', vs_clock());
        END $$;

        -- This node's vote, for a peer's replicator (routing §5.2): read
        -- every few seconds. Answering a vote promises it for a lease
        -- (vote_read_at); a vote being withdrawn is answered as none, so the
        -- node can change it once the last promise has run out.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_vote(p_epoch uuid) RETURNS jsonb
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE st vs_state; status text; vote smallint;
        BEGIN
          SELECT * INTO st FROM vs_state FOR UPDATE;
          IF NOT FOUND THEN RETURN jsonb_build_object('status', 'uninitialized'); END IF;
          status := CASE WHEN st.epoch <> p_epoch THEN 'epoch' WHEN NOT vs_same_database() THEN 'copy' ELSE st.state END;
          IF status = 'active' AND st.vote IS NOT NULL AND st.vote_withdrawn_at IS NULL THEN
            vote := st.vote;
            UPDATE vs_state SET vote_read_at = now();
          END IF;
          RETURN jsonb_build_object('status', status, 'origin', st.origin, 'vote', vote, 'routing', st.routing,
            -- catching up as Node.catching_up reads it: a replicator that hasn't looked lately isn't
            'catching', st.catching_up_since IS NOT NULL AND st.behind_at > now() - interval '#{Node::CATCH_UP_FRESH} seconds');
        END $$;

        -- A node joining through this one (§12.2): a new origin number, and its
        -- membership row (a write of this node, replicated to every other). A
        -- node rejoining under its name: its earlier origin is gone.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_register(p_node text, p_conninfo text) RETURNS smallint
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE o smallint;
        BEGIN
          LOCK TABLE vs_nodes IN EXCLUSIVE MODE;
          -- above every origin known here in any way: a seed that joined lately
          -- (its own registration made on its seed, after its copy) may not
          -- have its own row yet, nor others' (found by the soak test: two
          -- nodes given one origin)
          SELECT greatest((SELECT max(origin) FROM vs_nodes), (SELECT origin FROM vs_state), (SELECT max(origin) FROM vs_positions),
                          (SELECT max(origin) FROM vs_transactions), 0) + 1 INTO o;
          UPDATE vs_nodes SET state = 'gone' WHERE node = p_node AND state <> 'gone';
          INSERT INTO vs_nodes (origin, node, conninfo) VALUES (o, p_node, p_conninfo);
          RETURN o;
        END $$;

        -- Membership as this node holds it (§12.2: a join checks every node
        -- agrees, before and after registering): its own origin, and every row.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_membership() RETURNS jsonb
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
          SELECT jsonb_build_object('me', (SELECT origin FROM vs_state), 'copy', NOT coalesce(vs_same_database(), true),
            'nodes', coalesce((SELECT jsonb_agg(jsonb_build_array(id, origin, node, state, conninfo) ORDER BY origin, id) FROM vs_nodes), '[]'));
        $$;

        -- A registration withdrawn (a join that found another node given its
        -- origin, or couldn't confirm it everywhere): gone, as a removal is.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_unregister(p_id uuid) RETURNS void
        LANGUAGE sql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
          UPDATE vs_nodes SET state = 'gone' WHERE id = p_id AND state <> 'gone';
        $$;

        -- A table's name here for one a peer sent (§13): renamed here, its
        -- old name to the new (unless a table has that name again).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_table_now(p_tbl text) RETURNS text LANGUAGE sql STABLE AS $$
          SELECT coalesce((SELECT t.name FROM #{SCHEMA}.vs_tables t WHERE p_tbl = ANY (t.old_names)
                             AND NOT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_tables x WHERE x.name = p_tbl) LIMIT 1), p_tbl)
        $$;
        -- A unique index's name here for one a peer's claim names (§13): renamed here, the new.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_index_now(p_idx text) RETURNS text LANGUAGE sql STABLE AS $$
          SELECT coalesce((SELECT t.renamed_indexes->>p_idx FROM #{SCHEMA}.vs_tables t WHERE t.renamed_indexes ? p_idx LIMIT 1), p_idx)
        $$;
        -- A claim (§10): node p_node's record p_record wants key p_key of unique
        -- index p_idx. Granted unless a row here has the value (another
        -- record) or another live claim holds it; the claims' primary key
        -- makes two claims arriving at once collide atomically. A job's
        -- claim (§14.3): refused where the job is running or has run (a
        -- node behind, its row still pending, never runs it again once its
        -- claims are released).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_claim_grant(p_tbl text, p_idx text, p_key jsonb, p_record uuid, p_node smallint, p_clock bigint)
        RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE owner uuid; c vs_claims; st text;
        BEGIN
          -- (a table or index renamed here, named as before by a node not migrated yet)
          p_tbl := vs_table_now(p_tbl);
          p_idx := vs_index_now(p_idx);
          IF p_idx = '#{JOB_CLAIMS}' THEN
            -- FOR SHARE: waits for a transaction changing the job (its claimant
            -- starting or ending it here), then reads what it committed. Read
            -- without, a claim asked while this node ran the job (its running,
            -- done and the withdrawal of its own claim not committed yet) saw
            -- it pending and was granted: run twice (found by the soak, 2026-12-28)
            SELECT j.state INTO st FROM vs_jobs j WHERE j.id = p_record FOR SHARE;
            IF st IS NOT NULL AND st <> 'pending' THEN RETURN 'taken'; END IF;
          END IF;
          owner := vs_key_owner(p_idx, p_key);
          IF owner IS NOT NULL AND owner <> p_record THEN RETURN 'taken'; END IF;
          INSERT INTO vs_claims (idx, key, record_id, tbl, node, clock) VALUES (p_idx, p_key::text, p_record, p_tbl, p_node, p_clock)
            ON CONFLICT (idx, key) DO NOTHING;
          SELECT * INTO c FROM vs_claims WHERE idx = p_idx AND key = p_key::text;
          RETURN CASE WHEN c.record_id = p_record AND c.node = p_node THEN 'granted' ELSE 'claimed' END;
        END $$;

        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_claim_withdraw(p_idx text, p_key jsonb, p_record uuid) RETURNS void
        LANGUAGE sql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
          DELETE FROM vs_claims WHERE idx = vs_index_now(p_idx) AND key = p_key::text AND record_id = p_record;
        $$;

        -- A claim withdrawn by its own node only: a job's claims all name the
        -- job (record and key alike), so withdrawing by record, a node whose
        -- claim had lost took away the winner's, and a third node's then
        -- went through (found by the soak's claims test, 2026-12-28).
        -- (vs_claim_withdraw stays for nodes not yet updated.)
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_claim_release(p_idx text, p_key jsonb, p_record uuid, p_node smallint) RETURNS void
        LANGUAGE sql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
          DELETE FROM vs_claims WHERE idx = vs_index_now(p_idx) AND key = p_key::text AND record_id = p_record AND node = p_node;
        $$;

        -- A crashed claimant's check (§10): does its record exist there?
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_record_exists(p_tbl text, p_id uuid) RETURNS boolean
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        BEGIN
          RETURN vs_life((SELECT num FROM vs_tables WHERE name = vs_table_now(p_tbl)), p_id) IS NOT NULL;
        END $$;

        -- Consistency check (§15): each node's side of a comparison, the same
        -- functions here and on the peer. A row's hash is md5 of its jsonb
        -- (canonical: keys sorted) with only p_cols (the columns both nodes
        -- replicate, __vs_sync__ included); buckets by the id's last hex
        -- digits (random in uuid v4 and v7), each an xor of its rows' hashes.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_check_table(p_epoch uuid, p_tbl text) RETURNS regclass
        LANGUAGE plpgsql STABLE SET search_path = #{SCHEMA}, pg_catalog AS $$
        BEGIN
          IF (SELECT epoch FROM vs_state) IS DISTINCT FROM p_epoch THEN RAISE EXCEPTION 'not this cluster (epoch)'; END IF;
          IF NOT EXISTS (SELECT 1 FROM vs_tables WHERE name = p_tbl) THEN RAISE EXCEPTION 'not a replicated table: %', p_tbl; END IF;
          RETURN p_tbl::regclass;
        END $$;
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_check_exclude(p_rel regclass, p_cols text[]) RETURNS text[]
        LANGUAGE sql STABLE AS $$
          SELECT coalesce(array_agg(attname::text), '{}') FROM pg_attribute
          WHERE attrelid = p_rel AND attnum > 0 AND NOT attisdropped AND attname::text <> ALL (p_cols)
        $$;
        -- each replicated table's settings, as attaching left them: what a
        -- peer's consistency check compares with its own (§15)
        -- The alerts on here (§15.1): a peer emails one only if no node before
        -- it that it reaches has it on (that node emails it)
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_alert_keys() RETURNS SETOF text
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
          SELECT key FROM vs_alerts WHERE cleared_at IS NULL ORDER BY key
        $$;
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_table_settings()
        RETURNS TABLE (name text, local_columns text[], unique_opt_out text[], groups jsonb, merge_columns text[])
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
          SELECT t.name, ARRAY(SELECT unnest(t.local_columns) ORDER BY 1), ARRAY(SELECT unnest(t.unique_opt_out) ORDER BY 1), t.groups,
                 ARRAY(SELECT unnest(t.merge_columns) ORDER BY 1)
          FROM vs_tables t WHERE to_regclass(t.name) IS NOT NULL ORDER BY t.name -- (a dropped table's row kept for its log: a copy joined since has none)
        $$;
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_check_columns(p_epoch uuid, p_tbl text) RETURNS text[]
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE rel regclass := vs_check_table(p_epoch, p_tbl);
        BEGIN
          RETURN ARRAY(SELECT attname::text FROM pg_attribute WHERE attrelid = rel AND attnum > 0 AND NOT attisdropped
                         AND attname::text <> ALL (coalesce((SELECT local_columns FROM vs_tables WHERE name = p_tbl), '{}')) ORDER BY 1);
        END $$;
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_check_buckets(p_epoch uuid, p_tbl text, p_cols text[], p_width integer)
        RETURNS TABLE (bucket text, n bigint, h bigint)
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog
        SET TimeZone = 'UTC' SET IntervalStyle = 'postgres' SET extra_float_digits = 1 SET bytea_output = 'hex' AS $$
        DECLARE rel regclass := vs_check_table(p_epoch, p_tbl);
        BEGIN
          RETURN QUERY EXECUTE format(
            'SELECT right(t.id::text, %s), count(*), bit_xor((''x'' || left(md5((to_jsonb(t) - $1)::text), 16))::bit(64)::bigint) FROM %s t GROUP BY 1',
            greatest(1, least(p_width, 6)), rel) USING vs_check_exclude(rel, p_cols);
        END $$;
        -- The rows of some buckets, or of some ids (then with their values):
        -- id, hash, newest version.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_check_rows(p_epoch uuid, p_tbl text, p_cols text[], p_width integer, p_buckets text[], p_ids uuid[])
        RETURNS TABLE (id uuid, h text, v bigint, r jsonb)
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog
        SET TimeZone = 'UTC' SET IntervalStyle = 'postgres' SET extra_float_digits = 1 SET bytea_output = 'hex' AS $$
        DECLARE rel regclass := vs_check_table(p_epoch, p_tbl);
        BEGIN
          RETURN QUERY EXECUTE format(
            'SELECT t.id, md5(x::text), vs_sync_max(t.__vs_sync__), CASE WHEN $3 IS NULL THEN NULL ELSE x END
             FROM %s t, LATERAL (SELECT to_jsonb(t) - $1 AS x) j WHERE %s',
            rel, CASE WHEN p_ids IS NULL THEN format('right(t.id::text, %s) = ANY ($2)', greatest(1, least(p_width, 6))) ELSE 't.id = ANY ($3)' END)
            USING vs_check_exclude(rel, p_cols), p_buckets, p_ids;
        END $$;

        -- Is this still the database this node was made in (§12.3)? A dump
        -- restored into another cluster has another system identifier; a
        -- point-in-time restore, another timeline. Either stops writes.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_check_identity() RETURNS text LANGUAGE plpgsql AS $$
        DECLARE st #{SCHEMA}.vs_state; sid bigint; tl integer; dbo oid;
        BEGIN
          SELECT * INTO st FROM #{SCHEMA}.vs_state;
          IF NOT FOUND THEN RETURN NULL; END IF;
          SELECT system_identifier INTO sid FROM pg_control_system();
          SELECT timeline_id INTO tl FROM pg_control_checkpoint();
          SELECT oid INTO dbo FROM pg_database WHERE datname = current_database();
          IF st.db_oid IS NULL THEN   -- recorded since: a node from before records it now
            UPDATE #{SCHEMA}.vs_state SET db_oid = dbo;
            st.db_oid := dbo;
          END IF;
          IF st.state = 'active' AND (st.system_identifier IS DISTINCT FROM sid OR st.timeline IS DISTINCT FROM tl OR st.db_oid IS DISTINCT FROM dbo) THEN
            UPDATE #{SCHEMA}.vs_state SET state = 'stopped',
              reason = format('this database was restored or moved (system %s, timeline %s, database %s; was %s, %s, %s): copy a live node and rejoin, or confirm it lost nothing',
                              sid, tl, dbo, st.system_identifier, st.timeline, st.db_oid);
            RETURN 'stopped';
          END IF;
          RETURN st.state;
        END $$;

        -- Deletes a row while applying (§9.4, §9.5): its children by RESTRICT or
        -- NO ACTION foreign keys go first (the delete wins; each node does it
        -- itself and records their tombstones), CASCADE and SET NULL ones by
        -- PostgreSQL as usual.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_delete_row(p_tbl text, p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
        DECLARE fk record; cid uuid;
        BEGIN
          FOR fk IN
            SELECT #{SCHEMA}.vs_table_name(c.conrelid) AS child, a.attname AS col
            FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
            WHERE c.confrelid = p_tbl::regclass AND c.contype = 'f' AND c.conparentid = 0 AND c.confdeltype IN ('r', 'a') AND cardinality(c.conkey) = 1
              AND c.confkey[1] = (SELECT r.attnum FROM pg_attribute r WHERE r.attrelid = c.confrelid AND r.attname = 'id' AND NOT r.attisdropped)
              AND EXISTS (SELECT 1 FROM #{SCHEMA}.vs_tables t WHERE t.name = #{SCHEMA}.vs_table_name(c.conrelid))
          LOOP
            FOR cid IN EXECUTE format('SELECT id FROM %s WHERE %I = $1', fk.child, fk.col) USING p_id LOOP
              PERFORM #{SCHEMA}.vs_delete_row(fk.child, cid);
            END LOOP;
          END LOOP;
          PERFORM set_config('vs.row', '{}', true);
          EXECUTE format('DELETE FROM %s WHERE id = $1', p_tbl) USING p_id;
        END $$;

        -- Two records with one unique value (§11.2: made on both sides of a
        -- split, or an index settled after the fact): the one that took the value
        -- first keeps it, the other goes, on every node by the same rule. The
        -- incoming change (record p_id, row: as it would be) met the local
        -- holder of its key on index p_idx. Returns 'won' (the holder is gone:
        -- write again) or 'lost' (p_id is gone here). A loser made on this node
        -- is recorded as a conflict here (§9.7), with its row (the recycle bin).
        -- A unique value settled here (§10): the loser's delete logged as this
        -- node's own change, so every node deletes it whatever it saw. (Each
        -- node settling by itself diverges: a node that never sees the winner,
        -- deleted before reaching it, keeps the loser.) Several nodes may log
        -- it: a delete applies to its row's life once. vals: '~' the loser's
        -- latest version seen here; 'unique' why (its node records the loss).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_log_settled(p_num smallint, p_id uuid, p_life bigint, p_latest bigint, p_detail jsonb)
        RETURNS void LANGUAGE plpgsql AS $$
        DECLARE o smallint := nullif(current_setting('vs.me', true), '')::smallint; v bigint;
        BEGIN
          IF o IS NULL THEN RETURN; END IF;
          IF NOT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_transactions WHERE origin = o AND xid = pg_current_xact_id()) THEN
            INSERT INTO #{SCHEMA}.vs_transactions (origin, xid) VALUES (o, pg_current_xact_id());
          END IF;
          v := greatest(#{Attach.now_sql}, ((coalesce(p_latest, 0) >> 10) + 1) << 10) | o;
          INSERT INTO #{SCHEMA}.vs_changes (origin, xid, n, tbl, id, op, v, b, vals)
            VALUES (o, pg_current_xact_id(), nextval('#{SCHEMA}.vs_n'), p_num, p_id, 'D', v, coalesce(p_life, 0),
                    jsonb_build_object('~', coalesce(p_latest, 0), 'unique', p_detail));
        END $$;

        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_settle_unique(p_tbl text, p_num smallint, p_id uuid, p_op "char", p_v bigint, p_b bigint, p_idx text, p_row jsonb)
        RETURNS text LANGUAGE plpgsql AS $$
        DECLARE
          key jsonb := (#{SCHEMA}.vs_keys(p_num, p_row, true))->p_idx; holder uuid; hrow jsonb; mine bigint := nullif(current_setting('vs.me', true), '')::bigint;
          here jsonb; life bigint;
        BEGIN
          holder := #{SCHEMA}.vs_key_owner(p_idx, key);
          IF holder IS NULL OR holder = p_id THEN
            RAISE EXCEPTION 'unique violation on % not settled (key %)', p_idx, key;
          END IF;
          hrow := #{SCHEMA}.vs_row_json(p_num, holder);
          IF p_v < #{SCHEMA}.vs_key_version(p_idx, hrow->'__vs_sync__') THEN
            -- the incoming record took the value first: the holder goes
            PERFORM set_config('vs.side_id', holder::text, true);
            PERFORM set_config('vs.side_detail', jsonb_build_object('index', p_idx, 'key', key, 'kept', p_id)::text, true);
            PERFORM #{SCHEMA}.vs_delete_row(p_tbl, holder);
            PERFORM set_config('vs.side_id', '', true);
            PERFORM #{SCHEMA}.vs_log_settled(p_num, holder, coalesce((hrow->'__vs_sync__'->>'_')::bigint, 0),
                                             #{SCHEMA}.vs_sync_max(hrow->'__vs_sync__'), jsonb_build_object('index', p_idx, 'key', key, 'kept', p_id));
            RETURN 'won';
          END IF;
          -- the holder took it first: the incoming record goes
          here := #{SCHEMA}.vs_row_json(p_num, p_id);
          life := CASE WHEN p_op = 'I' THEN p_v ELSE coalesce((here->'__vs_sync__'->>'_')::bigint, p_b, 0) END;
          IF here IS NOT NULL THEN
            IF ((life & 1023)) = mine THEN
              INSERT INTO #{SCHEMA}.vs_conflicts (kind, tbl, record_id, detail)
                VALUES ('unique_loser', p_tbl, p_id, jsonb_build_object('index', p_idx, 'key', key, 'kept', holder, 'row', here - '__vs_sync__'));
            END IF;
            PERFORM #{SCHEMA}.vs_delete_row(p_tbl, p_id);
          END IF;
          INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v) VALUES (p_num, p_id, life, p_v)
            ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
          PERFORM #{SCHEMA}.vs_log_settled(p_num, p_id, life, greatest(p_v, coalesce(#{SCHEMA}.vs_sync_max(here->'__vs_sync__'), 0)),
                                           jsonb_build_object('index', p_idx, 'key', key, 'kept', holder));
          RETURN 'lost';
        END $$;

        -- One change, by the conflict rules (§9). Returns applied | stale |
        -- dropped | held. vals: column name -> value; '^column' -> the version
        -- of the parent row (its insert) the writer saw through that foreign
        -- key. p_b: the row's insert version the writer saw (updates, deletes).
        -- A restore re-inserts a deleted id: each insert starts a new life of the
        -- row, and a change only applies to the life it was made in.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_apply_change(p_tbl text, p_num smallint, p_id uuid, p_op "char", p_v bigint, p_b bigint, p_vals jsonb)
        RETURNS text LANGUAGE plpgsql AS $$
        DECLARE
          s jsonb; rowbase bigint; tomb bigint; win jsonb := '{}'; k text; val jsonb; lv bigint;
          r jsonb; cols text; col text; pid text; ptbl text; pnum smallint; action "char"; pbase bigint; ptomb bigint; gone boolean;
          -- the row's latest version the writer had seen ('~'), and this node's origin:
          -- a write of this node's the writer hadn't seen, overwritten or deleted,
          -- is a conflict, recorded here, where that write was made (§9.7)
          prev bigint := (p_vals->>'~')::bigint; me bigint := nullif(current_setting('vs.me', true), '')::bigint; latest bigint;
          lost jsonb := '{}'; lost_v bigint := 0; guard boolean; cname text; csch text; tries int := 0;
          tgroups jsonb; tmerge text[]; tquiet text[]; tquiet_set text[]; g jsonb; members text[]; done text[] := '{}'; m text;
          rj jsonb; cur jsonb; vm jsonb; dflt bigint; hit boolean; mk text; mv jsonb; kv bigint;
          vals jsonb := p_vals;   -- as it came (p_vals loses its parents' lives and '~' below)
        BEGIN
          SELECT t.life INTO tomb FROM #{SCHEMA}.vs_tombstones t WHERE t.tbl = p_num AND t.id = p_id;
          s := #{SCHEMA}.vs_row_sync(p_num, p_id);
          rowbase := coalesce((s->>'_')::bigint, 0);
          PERFORM set_config('vs.row_tbl', p_num::text, true);
          PERFORM set_config('vs.row_id', p_id::text, true);
          PERFORM set_config('vs.row_v', p_v::text, true);

          IF p_op = 'D' THEN
            -- the life the deleter saw, or an earlier one; not a later one (a restore)
            IF s IS NOT NULL AND rowbase <= coalesce(p_b, 0) THEN
              latest := coalesce((s->>'~')::bigint, #{SCHEMA}.vs_sync_max(s));
              IF p_vals ? 'unique' THEN
                -- a unique value settled elsewhere: this record lost it (§10)
                IF (rowbase & 1023) = me THEN
                  INSERT INTO #{SCHEMA}.vs_conflicts (kind, tbl, record_id, detail)
                    VALUES ('unique_loser', p_tbl, p_id, (p_vals->'unique') || jsonb_build_object('row', #{SCHEMA}.vs_row_json(p_num, p_id) - '__vs_sync__'));
                END IF;
              ELSIF (latest & 1023) = me AND latest > coalesce(prev, 0) THEN
                INSERT INTO #{SCHEMA}.vs_conflicts (kind, tbl, record_id, detail)
                  VALUES ('edit_lost_to_delete', p_tbl, p_id, jsonb_build_object('edit_version', latest, 'delete_version', p_v));
              END IF;
              PERFORM #{SCHEMA}.vs_delete_row(p_tbl, p_id);
            END IF;
            INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v) VALUES (p_num, p_id, coalesce(p_b, 0), p_v)
              ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
            RETURN 'applied';
          END IF;

          IF s IS NOT NULL THEN
            IF p_op = 'U' THEN
              IF coalesce(p_b, 0) < rowbase THEN RETURN 'dropped'; END IF;   -- made in an earlier life, deleted since
              IF coalesce(p_b, 0) > rowbase THEN RETURN 'held'; END IF;      -- in a later life, whose insert is on its way
            ELSIF p_v < rowbase THEN
              RETURN 'dropped';                                              -- an earlier life's insert
            END IF;
          ELSIF p_op = 'U' THEN
            RETURN CASE WHEN tomb IS NOT NULL AND coalesce(p_b, 0) <= tomb THEN 'dropped' ELSE 'held' END;
          ELSIF tomb IS NOT NULL AND tomb >= p_v THEN
            RETURN 'dropped';                                                -- this life (or a later one) was deleted
          END IF;

          -- parents (§9.5): the life of each parent the writer saw must be the one here
          FOR k, val IN SELECT key, value FROM jsonb_each(p_vals) WHERE key LIKE '^%' LOOP
            col := substr(k, 2);
            pid := p_vals->>col;
            CONTINUE WHEN pid IS NULL;
            SELECT #{SCHEMA}.vs_table_name(c.confrelid), c.confdeltype INTO ptbl, action
              FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
              WHERE c.conrelid = p_tbl::regclass AND c.contype = 'f' AND c.conparentid = 0 AND cardinality(c.conkey) = 1 AND a.attname = col
                AND c.confkey[1] = (SELECT r.attnum FROM pg_attribute r WHERE r.attrelid = c.confrelid AND r.attname = 'id' AND NOT r.attisdropped);
            CONTINUE WHEN ptbl IS NULL;
            pbase := NULL; ptomb := NULL; gone := false;
            SELECT tb.num INTO pnum FROM #{SCHEMA}.vs_tables tb WHERE tb.name = ptbl;
            pbase := #{SCHEMA}.vs_life(pnum, pid::uuid);
            IF pbase IS NULL THEN
              SELECT t.life INTO ptomb FROM #{SCHEMA}.vs_tombstones t JOIN #{SCHEMA}.vs_tables tb ON tb.num = t.tbl
                WHERE tb.name = ptbl AND t.id = pid::uuid;
              -- the parent on its way, or a later life of it (a restore) the writer saw
              IF ptomb IS NULL OR (val #>> '{}')::bigint > ptomb THEN RETURN 'held'; END IF;
              gone := true;
            ELSIF pbase > (val #>> '{}')::bigint THEN
              gone := true; ptomb := pbase;                                    -- the life it knew was deleted (then restored)
            ELSIF pbase < (val #>> '{}')::bigint THEN
              RETURN 'held';                                                   -- a later life of the parent is on its way
            END IF;
            IF gone THEN
              IF action IN ('n', 'd') THEN
                p_vals := jsonb_set(p_vals, ARRAY[col], 'null');               -- ON DELETE SET NULL, as if it had been here
              ELSE
                -- CASCADE, RESTRICT, NO ACTION: the parent's delete wins, the row goes
                IF s IS NOT NULL THEN
                  PERFORM #{SCHEMA}.vs_delete_row(p_tbl, p_id);
                END IF;
                INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v)
                  VALUES (p_num, p_id, CASE WHEN p_op = 'I' THEN p_v ELSE coalesce(p_b, 0) END, greatest(p_v, ptomb))
                  ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
                -- (the conflict is recorded where the row was made: its parent's
                -- delete takes it there, as a side effect)
                RETURN 'dropped';
              END IF;
            END IF;
          END LOOP;
          SELECT coalesce(jsonb_object_agg(key, value), '{}') INTO p_vals FROM jsonb_each(p_vals) WHERE key NOT LIKE '^%' AND key <> '~';

          IF s IS NOT NULL AND p_op = 'I' AND p_v > rowbase THEN
            -- a later life (a restore) arriving before the delete of this one:
            -- this life ends as a delete would end it (its children with it),
            -- then the later one is inserted
            PERFORM #{SCHEMA}.vs_delete_row(p_tbl, p_id);
            INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v) VALUES (p_num, p_id, rowbase, p_v)
              ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
            s := NULL;
          END IF;

          SELECT t.unique_guard INTO guard FROM #{SCHEMA}.vs_tables t WHERE t.num = p_num;
          IF s IS NULL THEN
            r := p_vals || jsonb_build_object('id', p_id, '__vs_sync__', jsonb_build_object('_', p_v, '~', p_v));
            LOOP
              BEGIN
                PERFORM set_config('vs.row', r::text, true);
                IF NOT #{SCHEMA}.vs_insert_row(p_num, r) THEN
                  -- a column the origin doesn't have yet (an older schema): only the
                  -- change's columns, so this node's defaults fill the others
                  SELECT string_agg(quote_ident(key), ', ') INTO cols FROM jsonb_object_keys(r) key;
                  EXECUTE format('INSERT INTO %s (%s) SELECT %s FROM jsonb_populate_record(NULL::%s, $1)', p_tbl, cols, cols, p_tbl) USING r;
                END IF;
                EXIT;
              EXCEPTION WHEN unique_violation THEN
                GET STACKED DIAGNOSTICS cname = CONSTRAINT_NAME, csch = SCHEMA_NAME;
                -- the row itself, inserted here meanwhile: this node's own insert
                -- of it, not yet committed when this change found no row (a cron
                -- slot's job, which every node inserts; found in production: the
                -- whole delivery refused, a few times an hour). The change is
                -- applied again, to that row.
                IF EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid = p_tbl::regclass AND c.contype = 'p'
                             AND c.conname = cname AND c.connamespace = csch::regnamespace)
                   AND #{SCHEMA}.vs_row_sync(p_num, p_id) IS NOT NULL THEN
                  RETURN #{SCHEMA}.vs_apply_change(p_tbl, p_num, p_id, p_op, p_v, p_b, vals);
                END IF;
                tries := tries + 1;
                IF NOT guard OR tries > 5 THEN RAISE; END IF;
                IF #{SCHEMA}.vs_settle_unique(p_tbl, p_num, p_id, p_op, p_v, p_b, csch || '.' || cname, r) = 'lost' THEN RETURN 'dropped'; END IF;
              END;
            END LOOP;
            DELETE FROM #{SCHEMA}.vs_claims WHERE record_id = p_id AND idx <> 'vs_jobs';   -- the row holds its values here now (a job's claim: until it's done)
            -- a job's end, arrived: its claim here is done with (not on pending: a
            -- cron slot's insert from another node arrives so, while a claim on it holds)
            IF p_tbl = '#{JOBS}' AND EXISTS (SELECT 1 FROM #{SCHEMA}.vs_jobs WHERE id = p_id AND state IN ('done', 'failed', 'skipped')) THEN
              DELETE FROM #{SCHEMA}.vs_claims WHERE record_id = p_id AND idx = 'vs_jobs';
            END IF;
            RETURN 'applied';
          END IF;

          -- the same life: each column by last write wins
          SELECT t.groups, t.merge_columns, t.quiet_columns, t.quiet_when_set INTO tgroups, tmerge, tquiet, tquiet_set FROM #{SCHEMA}.vs_tables t WHERE t.num = p_num;
          -- a column group, won or lost together (§9.2)
          FOR g IN SELECT * FROM jsonb_array_elements(coalesce(tgroups, '[]')) LOOP
            members := ARRAY(SELECT jsonb_array_elements_text(g));
            CONTINUE WHEN NOT (p_vals ?| members);
            done := done || members;
            SELECT max(#{SCHEMA}.vs_version_of(s->x, rowbase)) INTO lv FROM unnest(members) x;
            IF p_v > lv THEN
              IF (lv & 1023) = me AND lv > coalesce(prev, 0) THEN
                lost := lost || (SELECT jsonb_object_agg(x, p_vals->x) FROM unnest(members) x WHERE p_vals ? x);
                lost_v := greatest(lost_v, lv);
              END IF;
              FOREACH m IN ARRAY members LOOP
                CONTINUE WHEN NOT p_vals ? m;
                win := win || jsonb_build_object(m, p_vals->m);
                s := s || jsonb_build_object(m, p_v);
              END LOOP;
            END IF;
          END LOOP;
          FOR k, val IN SELECT * FROM jsonb_each(p_vals) LOOP
            CONTINUE WHEN k = ANY(done);
            IF k = ANY(tmerge) THEN
              -- jsonb merged by key (§9.3): each key set or removed by its own
              -- version ('*': the version of keys without one). A change gives the
              -- keys it set and removed ($merge, $del); a whole value (an insert's,
              -- or to or from a non-object) sets every key it's newer than and
              -- removes the others it's newer than, so either order ends the same.
              IF rj IS NULL THEN rj := #{SCHEMA}.vs_row_json(p_num, p_id); END IF;
              cur := CASE WHEN jsonb_typeof(rj->k) = 'object' THEN rj->k ELSE '{}' END;
              vm := CASE WHEN jsonb_typeof(s->k) = 'object' THEN s->k ELSE jsonb_build_object('*', #{SCHEMA}.vs_version_of(s->k, rowbase)) END;
              dflt := coalesce((vm->>'*')::bigint, rowbase);
              hit := false;
              IF jsonb_typeof(val) = 'object' AND (val ? '$merge' OR val ? '$del') THEN
                FOR mk, mv IN SELECT * FROM jsonb_each(coalesce(val->'$merge', '{}')) LOOP
                  kv := coalesce((vm->>mk)::bigint, dflt);
                  IF p_v > kv THEN
                    IF (kv & 1023) = me AND kv > coalesce(prev, 0) THEN lost := lost || jsonb_build_object(k || '.' || mk, mv); lost_v := greatest(lost_v, kv); END IF;
                    cur := cur || jsonb_build_object(mk, mv);
                    vm := vm || jsonb_build_object(mk, p_v);
                    hit := true;
                  END IF;
                END LOOP;
                FOR mk IN SELECT jsonb_array_elements_text(coalesce(val->'$del', '[]')) LOOP
                  kv := coalesce((vm->>mk)::bigint, dflt);
                  IF p_v > kv THEN
                    cur := cur - mk;
                    vm := vm || jsonb_build_object(mk, p_v);
                    hit := true;
                  END IF;
                END LOOP;
              ELSE
                FOR mk IN SELECT x FROM jsonb_object_keys(cur) x UNION SELECT x FROM jsonb_object_keys(CASE WHEN jsonb_typeof(val) = 'object' THEN val ELSE '{}' END) x LOOP
                  kv := coalesce((vm->>mk)::bigint, dflt);
                  IF p_v > kv THEN
                    IF (kv & 1023) = me AND kv > coalesce(prev, 0) THEN lost := lost || jsonb_build_object(k || '.' || mk, val->mk); lost_v := greatest(lost_v, kv); END IF;
                    cur := CASE WHEN jsonb_typeof(val) = 'object' AND val ? mk THEN cur || jsonb_build_object(mk, val->mk) ELSE cur - mk END;
                    vm := vm - mk;                -- its version now p_v: the new '*'
                  END IF;
                END LOOP;
                IF p_v > dflt THEN
                  vm := vm || jsonb_build_object('*', p_v);
                  hit := true;
                  -- every key now from this write: the value is the write itself (NULL, an array, ...)
                  IF NOT EXISTS (SELECT 1 FROM jsonb_object_keys(vm) x WHERE x <> '*' AND (vm->>x)::bigint > p_v) THEN cur := val; END IF;
                END IF;
              END IF;
              -- versions no newer than '*' say nothing more; only '*' left: a plain version
              SELECT jsonb_object_agg(x.key, x.value) INTO vm FROM jsonb_each(vm) x
                WHERE x.key = '*' OR (x.value #>> '{}')::bigint > (vm->>'*')::bigint;
              IF hit THEN
                win := win || jsonb_build_object(k, cur);
                s := s || jsonb_build_object(k, CASE WHEN (SELECT count(*) FROM jsonb_object_keys(vm)) = 1 THEN vm->'*' ELSE vm END);
              END IF;
              CONTINUE;
            END IF;
            lv := #{SCHEMA}.vs_version_of(s->k, rowbase);
            IF p_v > lv THEN
              IF (lv & 1023) = me AND lv > coalesce(prev, 0) THEN
                lost := lost || jsonb_build_object(k, val);   -- this node's edit of k, overwritten by one that hadn't seen it
                lost_v := greatest(lost_v, lv);
              END IF;
              win := win || jsonb_build_object(k, val);
              s := s || jsonb_build_object(k, p_v);
            END IF;
          END LOOP;
          IF lost <> '{}' THEN
            -- nothing lost where this node's value is the winner's (several
            -- nodes writing the same at once: at boot, loading the same
            -- pages, seeds, settings), nor in updated_at, lock_version and the
            -- table's quiet columns, which differ on every write (§9.7): a
            -- conflict only when real data was lost. The apply is the same.
            IF rj IS NULL THEN rj := #{SCHEMA}.vs_row_json(p_num, p_id); END IF;
            -- (quiet_when_set: two values, both set, only theirs differing: two
            -- nodes stamping the same event, an alert cleared on both; one
            -- NULL is a real difference, closed on one, open on the other)
            SELECT coalesce(jsonb_object_agg(x.key, x.value), '{}') INTO lost FROM jsonb_each(lost) x
              WHERE x.key <> ALL (ARRAY['updated_at', 'lock_version'] || coalesce(tquiet, '{}'))
                AND NOT (x.key = ANY(coalesce(tquiet_set, '{}')) AND jsonb_typeof(x.value) IS DISTINCT FROM 'null'
                         AND jsonb_typeof(rj->x.key) IS DISTINCT FROM 'null' AND rj ? x.key)
                AND (CASE WHEN rj ? x.key THEN rj->x.key
                          WHEN split_part(x.key, '.', 1) = ANY(tmerge) THEN rj->split_part(x.key, '.', 1)->substr(x.key, length(split_part(x.key, '.', 1)) + 2)
                     END) IS DISTINCT FROM x.value;
          END IF;
          IF lost <> '{}' THEN
            INSERT INTO #{SCHEMA}.vs_conflicts (kind, tbl, record_id, detail)
              VALUES ('overwritten', p_tbl, p_id, jsonb_build_object('values', lost, 'version', p_v, 'lost_version', lost_v));
          END IF;
          IF win = '{}' THEN RETURN 'stale'; END IF;
          s := s || jsonb_build_object('~', greatest(coalesce((s->>'~')::bigint, #{SCHEMA}.vs_sync_max(s)), p_v));
          r := win || jsonb_build_object('__vs_sync__', s);
          LOOP
            BEGIN
              PERFORM set_config('vs.row', r::text, true);
              PERFORM #{SCHEMA}.vs_update_row(p_num, p_id, r);
              EXIT;
            EXCEPTION WHEN unique_violation THEN
              GET STACKED DIAGNOSTICS cname = CONSTRAINT_NAME, csch = SCHEMA_NAME;
              tries := tries + 1;
              IF NOT guard OR tries > 5 THEN RAISE; END IF;
              IF #{SCHEMA}.vs_settle_unique(p_tbl, p_num, p_id, p_op, p_v, p_b, csch || '.' || cname,
                                            #{SCHEMA}.vs_row_json(p_num, p_id) || win) = 'lost' THEN RETURN 'dropped'; END IF;
            END;
          END LOOP;
          DELETE FROM #{SCHEMA}.vs_claims WHERE record_id = p_id AND idx <> 'vs_jobs';   -- the row holds its values here now (a job's claim: until it's done)
            -- a job's end, arrived: its claim here is done with (not on pending: a
            -- cron slot's insert from another node arrives so, while a claim on it holds)
            IF p_tbl = '#{JOBS}' AND EXISTS (SELECT 1 FROM #{SCHEMA}.vs_jobs WHERE id = p_id AND state IN ('done', 'failed', 'skipped')) THEN
              DELETE FROM #{SCHEMA}.vs_claims WHERE record_id = p_id AND idx = 'vs_jobs';
            END IF;
          RETURN 'applied';
        END $$;

        -- A batch with its changes' tables under this node's names (§13): a
        -- table renamed here, still named by its old name (a node not
        -- migrated yet). Nothing to do unless a table here was renamed.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_retable(p_batch jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
        DECLARE m jsonb;
        BEGIN
          SELECT jsonb_object_agg(o, t.name) INTO m FROM #{SCHEMA}.vs_tables t, unnest(t.old_names) o
            WHERE NOT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_tables x WHERE x.name = o);
          IF m IS NULL THEN RETURN p_batch; END IF;
          RETURN jsonb_set(p_batch, '{txs}', coalesce((
            SELECT jsonb_agg(CASE WHEN tx ? 'changes' THEN jsonb_set(tx, '{changes}', coalesce((
                     SELECT jsonb_agg(CASE WHEN m ? (c->>'t') THEN jsonb_set(c, '{t}', m->(c->>'t')) ELSE c END ORDER BY ci)
                     FROM jsonb_array_elements(tx->'changes') WITH ORDINALITY x(c, ci)), '[]')) ELSE tx END ORDER BY ti)
            FROM jsonb_array_elements(p_batch->'txs') WITH ORDINALITY y(tx, ti)), '[]'));
        END $$;

        -- A change's values under the names this node uses (§13): a column
        -- renamed here, its old name (a node not migrated yet, a sender
        -- started before) to the new; '^name' (a parent's life) too.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_rekey(p_renamed jsonb, v jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
          SELECT CASE WHEN p_renamed IS NULL OR p_renamed = '{}' OR v IS NULL OR jsonb_typeof(v) <> 'object' THEN v
                 ELSE coalesce((SELECT jsonb_object_agg(CASE WHEN left(e.key, 1) = '^' AND p_renamed ? substr(e.key, 2) THEN '^' || (p_renamed->>substr(e.key, 2))
                                                             WHEN p_renamed ? e.key THEN p_renamed->>e.key ELSE e.key END, e.value)
                                FROM jsonb_each(v) e), '{}') END
        $$;

        -- A column's value from a blob: the column's type decides how (§7.4).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_blob_value(p_tbl text, p_col text, b bytea) RETURNS jsonb
        LANGUAGE plpgsql STABLE AS $$
        DECLARE ty text;
        BEGIN
          -- (an old name, the column renamed here: the new one's type)
          SELECT coalesce((SELECT t.renamed->>p_col FROM #{SCHEMA}.vs_tables t WHERE t.name = p_tbl), p_col) INTO p_col;
          SELECT format_type(a.atttypid, NULL) INTO ty FROM pg_attribute a
            WHERE a.attrelid = p_tbl::regclass AND a.attname = p_col AND NOT a.attisdropped;
          IF ty = 'bytea' THEN RETURN to_jsonb(b); END IF;
          IF ty IN ('json', 'jsonb') THEN RETURN convert_from(b, 'UTF8')::jsonb; END IF;
          RETURN to_jsonb(convert_from(b, 'UTF8'));
        END $$;

        -- A change as it arrived, with its large values (blobs) turned into
        -- values; 'large' lists them (they're kept by reference in the relay copy).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_resolve(ch jsonb, p_blobs bytea[]) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
        DECLARE vals jsonb := coalesce(ch->'vals', '{}'); k text; val jsonb;
        BEGIN
          FOR k, val IN SELECT * FROM jsonb_each(coalesce(ch->'blobs', '{}')) LOOP
            vals := vals || jsonb_build_object(k, #{SCHEMA}.vs_blob_value(ch->>'t', k, p_blobs[(val #>> '{}')::int]));
          END LOOP;
          RETURN (ch - 'blobs') || jsonb_build_object('vals', vals,
            'large', coalesce((SELECT jsonb_agg(key) FROM jsonb_object_keys(coalesce(ch->'blobs', '{}')) key), '[]'));
        END $$;

        -- Applies one resolved change of origin o's transaction (seq, xid):
        -- the conflict rules, held when it must wait, and its relay copy (§7.5).
        -- Returns true when applied (not held).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_apply_one(o smallint, p_seq bigint, p_xid xid8, ch jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
        DECLARE
          num smallint; guard boolean; vals jsonb := ch->'vals'; res text; cols int2[]; small jsonb; attnums jsonb; ren jsonb;
        BEGIN
          -- a settled unique value's loser (§10): why, beside the values (a node
          -- without this knows nothing of it, and isn't paused by it)
          IF ch ? 'unique' THEN vals := coalesce(vals, '{}') || jsonb_build_object('unique', ch->'unique'); END IF;
          SELECT t.num, t.fk_guard, t.renamed INTO num, guard, ren FROM #{SCHEMA}.vs_tables t WHERE t.name = ch->>'t';
          IF ren <> '{}' THEN -- (old names, renamed here: as the new, values and the large list alike)
            vals := #{SCHEMA}.vs_rekey(ren, vals);
            IF jsonb_typeof(ch->'large') = 'array' THEN
              ch := jsonb_set(ch, '{large}', (SELECT coalesce(jsonb_agg(coalesce(ren->>(l #>> '{}'), l #>> '{}')), '[]') FROM jsonb_array_elements(ch->'large') l));
            END IF;
            IF ch ? 'vals' THEN ch := jsonb_set(ch, '{vals}', #{SCHEMA}.vs_rekey(ren, ch->'vals')); END IF;
          END IF;
          IF guard THEN
            -- a foreign key the parent check doesn't cover may still fail: wait
            -- for its parent (a subtransaction, so only where needed)
            BEGIN
              res := #{SCHEMA}.vs_apply_change(ch->>'t', num, (ch->>'id')::uuid, (ch->>'op')::"char", (ch->>'v')::bigint, (ch->>'b')::bigint, vals);
            EXCEPTION WHEN foreign_key_violation THEN
              res := 'held';
            END;
          ELSE
            res := #{SCHEMA}.vs_apply_change(ch->>'t', num, (ch->>'id')::uuid, (ch->>'op')::"char", (ch->>'v')::bigint, (ch->>'b')::bigint, vals);
          END IF;
          IF res = 'held' THEN
            -- held, its values never met the columns: one this node's column
            -- can't take (a node's migration apart from this one's) would fail
            -- every later delivery once retried; it pauses now instead (§13)
            IF ch->>'op' <> 'D' THEN
              EXECUTE format('SELECT jsonb_populate_record(NULL::%s, $1)', (ch->>'t')::regclass) USING vals;
            END IF;
            INSERT INTO #{SCHEMA}.vs_held (origin, seq, tbl, id, op, v, b, vals, reason)
              VALUES (o, p_seq, ch->>'t', (ch->>'id')::uuid, (ch->>'op')::"char", (ch->>'v')::bigint, (ch->>'b')::bigint, vals, 'waiting');
          END IF;
          small := '{}';
          IF ch->>'op' <> 'D' THEN
            -- column names to this node's numbers (vs_attnums: generated, no
            -- catalog lookup; once a change: it parses the table's whole map,
            -- a call a column was a fifth of applying, profiled)
            attnums := #{SCHEMA}.vs_attnums(num);
            SELECT coalesce(array_agg(a.num) FILTER (WHERE e.key NOT LIKE '^%'), '{}'),
                   coalesce(jsonb_object_agg(CASE WHEN e.key LIKE '^%' THEN '^' ELSE '' END || a.num::text, e.value)
                            FILTER (WHERE e.key LIKE '^%' OR NOT (ch->'large') ? e.key), '{}')
              INTO cols, small
              FROM jsonb_each(vals) e, LATERAL (SELECT (attnums->>ltrim(e.key, '^'))::int2 AS num) a
              WHERE a.num IS NOT NULL;
          END IF;
          IF ch->'vals' ? '~' THEN small := small || jsonb_build_object('~', ch->'vals'->'~'); END IF;
          IF ch ? 'unique' THEN small := small || jsonb_build_object('unique', ch->'unique'); END IF;   -- (relayed as it came)
          INSERT INTO #{SCHEMA}.vs_changes (origin, xid, n, tbl, id, op, v, b, cols, vals, k)
            VALUES (o, p_xid, nextval('#{SCHEMA}.vs_n'), num, (ch->>'id')::uuid, (ch->>'op')::"char", (ch->>'v')::bigint, (ch->>'b')::bigint,
                    CASE WHEN ch->>'op' = 'D' THEN NULL ELSE cols END, small, (ch->>'k')::int);
          RETURN res <> 'held';
        END $$;

        -- A transaction of origin o fully here: its relay row and the position.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_complete(o smallint, p_seq bigint, p_xid xid8, p_at timestamptz, p_size integer, p_splittable boolean)
        RETURNS void LANGUAGE sql AS $$
          INSERT INTO #{SCHEMA}.vs_transactions (origin, xid, seq, at, size, splittable) VALUES (o, p_xid, p_seq, p_at, p_size, p_splittable);
          INSERT INTO #{SCHEMA}.vs_positions (origin, seq) VALUES (o, p_seq)
            ON CONFLICT (origin) DO UPDATE SET seq = greatest(#{SCHEMA}.vs_positions.seq, EXCLUDED.seq);
        $$;

        -- A resolved change's first value this node's column can't take, as
        -- 'table.column: error' (a type changed on one node and not the
        -- other, §13); NULL when every value fits.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_misfit(ch jsonb) RETURNS text LANGUAGE plpgsql AS $$
        DECLARE vals jsonb := coalesce(ch->'vals', '{}'); ren jsonb; k text; val jsonb;
        BEGIN
          IF ch->>'op' = 'D' OR to_regclass(ch->>'t') IS NULL THEN RETURN NULL; END IF;
          SELECT t.renamed INTO ren FROM #{SCHEMA}.vs_tables t WHERE t.name = ch->>'t';
          IF coalesce(ren, '{}') <> '{}' THEN vals := #{SCHEMA}.vs_rekey(ren, vals); END IF;
          FOR k, val IN SELECT * FROM jsonb_each(vals) LOOP
            CONTINUE WHEN k LIKE '^%' OR k IN ('~', 'unique');
            BEGIN
              EXECUTE format('SELECT jsonb_populate_record(NULL::%s, $1)', (ch->>'t')::regclass) USING jsonb_build_object(k, val);
            EXCEPTION WHEN data_exception OR datatype_mismatch THEN
              RETURN (ch->>'t') || '.' || k || ': ' || SQLERRM;
            END;
          END LOOP;
          RETURN NULL;
        END $$;

        -- Applies a batch of transactions from a peer (§7.4), in one
        -- transaction; returns this node's positions.
        -- batch: {"txs": [{"origin", "seq", "xid", "at", "size", "splittable", "changes": [{"t", "id", "op", "v", "b", "vals", "blobs"}]}]}
        -- A large transaction comes in parts, one per batch, each with
        -- "part": {"at": changes before it, "count": its changes}, counted in
        -- its origin's places (each change's "k"; a part may hold fewer, its
        -- sender leaving out a change whose row is gone): an all-or-nothing
        -- one is staged until its last part, then applied at once; a
        -- splittable one is applied part by part.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_apply(p_epoch uuid, p_batch jsonb, p_blobs bytea[])
        RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE
          st vs_state; tx jsonb; ch jsonb; o smallint; seq_ bigint; xid_ xid8; pos bigint; applied int := 0; held int := 0;
          h vs_held; num smallint; res text; missing text; stg vs_staging; i int; staged vs_staged;
        BEGIN
          -- one batch at a time here, whichever peer sends it (§7.2): two applied
          -- side by side each miss what the other hasn't committed (a delete
          -- finding no row while another's insert of it commits: the row and
          -- its tombstone both, for good), and deadlock on rows both touch
          PERFORM pg_advisory_xact_lock(#{APPLY_LOCK});
          p_batch := vs_retable(p_batch); -- (a table renamed here, by its old name: the new)
          SELECT * INTO st FROM vs_state;
          IF NOT FOUND OR st.epoch <> p_epoch THEN
            RETURN jsonb_build_object('status', 'epoch');
          END IF;
          IF st.state <> 'active' THEN
            RETURN jsonb_build_object('status', st.state, 'reason', st.reason);
          END IF;
          IF NOT vs_same_database() THEN
            RETURN jsonb_build_object('status', 'copy', 'reason', 'a copy of ' || st.node || ', not joined yet (or restored)');
          END IF;

          -- a table or column this node doesn't have: pause (§13), before applying anything
          -- (each table and each table's column name once, however many
          -- changes carry it: per key, a wide table's batch took a second)
          WITH bc AS MATERIALIZED (
            SELECT c FROM jsonb_array_elements(p_batch->'txs') t, jsonb_array_elements(t->'changes') c
          ), bt AS MATERIALIZED (
            -- (a table dropped here, its vs_tables row kept: as not here; the
            -- sender drops its changes once it's dropped there too)
            SELECT DISTINCT bc.c->>'t' AS tname, CASE WHEN to_regclass(vt.name) IS NOT NULL THEN vt.num END AS tnum FROM bc LEFT JOIN vs_tables vt ON vt.name = bc.c->>'t'
          ), bk AS (
            SELECT DISTINCT bc.c->>'t' AS tname, key FROM bc, jsonb_object_keys(coalesce(bc.c->'vals', '{}') || coalesce(bc.c->'blobs', '{}')) key
              WHERE key <> '~'
          )
          SELECT string_agg(DISTINCT m, ', ') INTO missing FROM (
            SELECT bt.tname AS m FROM bt WHERE bt.tnum IS NULL
            UNION
            SELECT bk.tname || '.' || bk.key FROM bk JOIN (SELECT bt.tname, vs_attnums(bt.tnum) AS cols FROM bt WHERE bt.tnum IS NOT NULL OFFSET 0) ba ON ba.tname = bk.tname
              -- known to replication here (attached), not only in the catalog: a
              -- column added by a migration still running isn't yet, and a
              -- value for it would be dropped while the rest applied
              WHERE NOT coalesce(ba.cols ? ltrim(bk.key, '^'), false)
          ) x;
          IF missing IS NOT NULL THEN
            RETURN jsonb_build_object('status', 'paused', 'reason', 'unknown: ' || missing, 'positions', vs_positions_json());
          END IF;

          PERFORM set_config('vs.applying', 'on', true);
          PERFORM set_config('vs.me', st.origin::text, true);
          BEGIN
          FOR tx IN SELECT * FROM jsonb_array_elements(p_batch->'txs') LOOP
            o := (tx->>'origin')::smallint;
            seq_ := (tx->>'seq')::bigint;
            xid_ := (tx->>'xid')::xid8;
            PERFORM set_config('vs.apply_origin', o::text, true); -- (its tombstones: written in this transaction, §9.4)
            PERFORM set_config('vs.apply_seq', seq_::text, true);
            SELECT p.seq INTO pos FROM vs_positions p WHERE p.origin = o;
            CONTINUE WHEN pos IS NOT NULL AND seq_ <= pos;   -- already here
            -- the sender takes this node to hold origin's transactions up to
            -- 'after' and holds none between: if this node has less (its record
            -- of this node out of date: the database replaced; or the sender's
            -- log pruned past it), applying would skip what's between, for good
            IF tx ? 'after' AND coalesce(pos, 0) < (tx->>'after')::bigint THEN
              RETURN jsonb_build_object('status', 'resume', 'positions', vs_positions_json(), 'staging', vs_staging_json());
            END IF;

            IF tx ? 'part' THEN
              SELECT * INTO stg FROM vs_staging s WHERE s.origin = o AND s.seq = seq_;
              IF NOT FOUND THEN
                INSERT INTO vs_staging (origin, seq, xid, at, total, splittable)
                  VALUES (o, seq_, xid_, (tx->>'at')::timestamptz, (tx->>'size')::int, coalesce((tx->>'splittable')::boolean, false))
                  RETURNING * INTO stg;
              END IF;
              IF (tx->'part'->>'at')::int <> stg.received THEN
                -- not the part expected (a retry, another sender): say where to go on from
                RETURN jsonb_build_object('status', 'resume', 'positions', vs_positions_json(), 'staging', vs_staging_json());
              END IF;
              i := stg.received;
              FOR ch IN SELECT * FROM jsonb_array_elements(tx->'changes') LOOP
                ch := vs_resolve(ch, p_blobs);
                IF stg.splittable THEN
                  IF vs_apply_one(o, seq_, xid_, ch) THEN applied := applied + 1; ELSE held := held + 1; END IF;
                ELSE
                  INSERT INTO vs_staged (origin, seq, k, change) VALUES (o, seq_, coalesce((ch->>'k')::int, i), ch);
                END IF;
                i := i + 1;
              END LOOP;
              stg.received := stg.received + (tx->'part'->>'count')::int;
              IF stg.received < stg.total THEN
                UPDATE vs_staging s SET received = stg.received WHERE s.origin = o AND s.seq = seq_;
              ELSE
                IF NOT stg.splittable THEN
                  -- the last part: the whole transaction now, all or nothing
                  FOR staged IN SELECT * FROM vs_staged s WHERE s.origin = o AND s.seq = seq_ ORDER BY s.k LOOP
                    IF vs_apply_one(o, seq_, xid_, staged.change) THEN applied := applied + 1; ELSE held := held + 1; END IF;
                  END LOOP;
                  DELETE FROM vs_staged s WHERE s.origin = o AND s.seq = seq_;
                END IF;
                DELETE FROM vs_staging s WHERE s.origin = o AND s.seq = seq_;
                PERFORM vs_complete(o, seq_, xid_, stg.at, stg.total, stg.splittable);
              END IF;
            ELSE
              FOR ch IN SELECT * FROM jsonb_array_elements(tx->'changes') LOOP
                IF vs_apply_one(o, seq_, xid_, vs_resolve(ch, p_blobs)) THEN applied := applied + 1; ELSE held := held + 1; END IF;
              END LOOP;
              PERFORM vs_complete(o, seq_, xid_, (tx->>'at')::timestamptz, (tx->>'size')::int, coalesce((tx->>'splittable')::boolean, false));
            END IF;
          END LOOP;
          EXCEPTION WHEN data_exception OR datatype_mismatch THEN
            -- a value a column here can't take: a type changed on one node and
            -- not yet on the other (§13). Paused, nothing applied, until their
            -- migrations agree (the sender's own rewrites its log: its values
            -- then come from its rows); before, an error, and a value logged
            -- before the sender's migration failed every try, for good (found
            -- probing type changes). Any other error stays one.
            FOR tx IN SELECT * FROM jsonb_array_elements(p_batch->'txs') LOOP
              FOR ch IN SELECT * FROM jsonb_array_elements(tx->'changes') LOOP
                missing := coalesce(missing, vs_misfit(vs_resolve(ch, p_blobs)));
              END LOOP;
              IF tx ? 'part' THEN
                -- an all-or-nothing transaction's earlier parts, staged: one
                -- among them taken again from its start (the sender's values
                -- from its rows by then)
                res := NULL;
                FOR ch IN SELECT s.change FROM vs_staged s WHERE s.origin = (tx->>'origin')::smallint AND s.seq = (tx->>'seq')::bigint ORDER BY s.k LOOP
                  res := vs_misfit(ch);
                  EXIT WHEN res IS NOT NULL;
                END LOOP;
                IF res IS NOT NULL THEN
                  DELETE FROM vs_staged s WHERE s.origin = (tx->>'origin')::smallint AND s.seq = (tx->>'seq')::bigint;
                  DELETE FROM vs_staging s WHERE s.origin = (tx->>'origin')::smallint AND s.seq = (tx->>'seq')::bigint;
                  missing := coalesce(missing, res);
                END IF;
              END IF;
            END LOOP;
            IF missing IS NULL THEN RAISE; END IF;
            RETURN jsonb_build_object('status', 'paused', 'reason', 'a value of another type: ' || missing,
              'positions', vs_positions_json(), 'staging', vs_staging_json());
          END;

          -- held changes whose row or parent may have arrived
          FOR h IN SELECT * FROM vs_held ORDER BY hid LOOP
            PERFORM set_config('vs.apply_origin', h.origin::text, true); -- (the held change's own transaction)
            PERFORM set_config('vs.apply_seq', h.seq::text, true);
            BEGIN
              SELECT t.num INTO num FROM vs_tables t WHERE t.name = h.tbl;
              res := vs_apply_change(h.tbl, num, h.id, h.op, h.v, h.b, h.vals);
            EXCEPTION WHEN foreign_key_violation OR data_exception OR datatype_mismatch THEN
              res := 'held'; -- (a value its column can't take: never held so, §13; kept, not every delivery failed)
            END;
            IF res <> 'held' THEN DELETE FROM vs_held WHERE hid = h.hid; END IF;
          END LOOP;

          IF applied > 0 THEN PERFORM pg_notify('vs_applied', ''); END IF;   -- this node's hooks (§9.8)
          RETURN jsonb_build_object('status', 'ok', 'applied', applied, 'held', held,
            'positions', vs_positions_json(), 'staging', vs_staging_json(),
            'head', (SELECT max(seq) FROM vs_transactions WHERE origin = st.origin),
            'now', vs_clock());
        END $$;
      SQL
    end
  end
end
