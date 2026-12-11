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
      # A changed value this large (bytes, as stored) isn't copied into the
      # log; it's read from the row when sent (§6.2).
      LARGE = 2048
      # Commits that logged changes take this advisory lock to stamp their seq.
      STAMP_LOCK = 7_337_001

      # What a peer may call (§7.1); every other replication function is the
      # app's own (not callable by PUBLIC).
      PEER_FUNCTIONS = [ 'vs_hello(uuid, smallint)', 'vs_apply(uuid, jsonb, bytea[])', 'vs_register(text, text)' ].freeze
      PEER_ROLE = 'vs_peer'

      def install!(conn)
        conn.execute(tables_sql)
        conn.execute(functions_sql)
        conn.execute(privileges_sql)
      end

      def privileges_sql
        own = %w[vs_now() vs_next(bigint,smallint) vs_sync_max(jsonb) vs_tx() vs_positions_json() vs_delete_row(text,uuid)
                 vs_apply_change(text,smallint,uuid,"char",bigint,bigint,jsonb) vs_blob_value(text,text,bytea)] + PEER_FUNCTIONS
        <<~SQL
          #{own.map { |f| "REVOKE ALL ON FUNCTION #{SCHEMA}.#{f} FROM PUBLIC;" }.join("\n")}
          DO $$ BEGIN
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{PEER_ROLE}') THEN
              EXECUTE 'GRANT USAGE ON SCHEMA #{SCHEMA} TO #{PEER_ROLE}';
              #{PEER_FUNCTIONS.map { |f| "EXECUTE 'GRANT EXECUTE ON FUNCTION #{SCHEMA}.#{f} TO #{PEER_ROLE}';" }.join("\n          ")}
            END IF;
          END $$;
        SQL
      end

      # The role peers log in as (§3.2): no table access, only PEER_FUNCTIONS
      # (granted in each database by install!). Needs a user that may create
      # roles; otherwise role_sql is what an administrator runs.
      def create_role!(conn, password:) = conn.execute(role_sql(conn, password))

      def role_sql(conn, password) = <<~SQL
        DO $$ BEGIN
          IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{PEER_ROLE}') THEN
            CREATE ROLE #{PEER_ROLE} LOGIN;
          END IF;
        END $$;
        ALTER ROLE #{PEER_ROLE} LOGIN PASSWORD #{conn.quote(password)};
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
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_nodes (
          origin smallint PRIMARY KEY,
          node text NOT NULL,
          conninfo text,
          state text NOT NULL DEFAULT 'active',      -- active | gone
          created_at timestamptz NOT NULL DEFAULT now()
        );
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_tables (
          num smallint PRIMARY KEY,
          name text NOT NULL UNIQUE,
          local_columns text[] NOT NULL DEFAULT '{}'
        );
        CREATE SEQUENCE IF NOT EXISTS #{SCHEMA}.vs_seq;
        CREATE SEQUENCE IF NOT EXISTS #{SCHEMA}.vs_n;
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_transactions (
          origin smallint NOT NULL,
          xid xid8 NOT NULL,
          seq bigint,                                -- stamped at commit (own) or the origin's (received)
          at timestamptz,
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
          PRIMARY KEY (origin, xid, n)
        );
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
        CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_conflicts (
          cid bigserial PRIMARY KEY,
          kind text NOT NULL,
          tbl text,
          id uuid,
          detail jsonb,
          created_at timestamptz NOT NULL DEFAULT now()
        );
      SQL

      def functions_sql = <<~SQL
        -- The clock (§5): (ms since 2025, counter, origin) packed in a bigint.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_now() RETURNS bigint LANGUAGE sql VOLATILE AS $$
          SELECT ((floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint - #{EPOCH_MS}) << 20)
        $$;
        -- The version of a write after `prev` (a row's newest version, or a
        -- tombstone's): later than both the clock and prev.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_next(prev bigint, o smallint) RETURNS bigint LANGUAGE sql VOLATILE AS $$
          SELECT greatest(#{SCHEMA}.vs_now(), ((coalesce(prev, 0) >> 10) + 1) << 10) | o
        $$;
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_sync_max(s jsonb) RETURNS bigint LANGUAGE sql IMMUTABLE AS $$
          SELECT max(value::bigint) FROM jsonb_each_text(coalesce(s, '{}'))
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
          SELECT * INTO st FROM #{SCHEMA}.vs_state;
          IF NOT FOUND THEN RETURN NULL; END IF;
          IF st.state <> 'active' THEN
            RAISE EXCEPTION 'this node does not accept writes (%): %', st.state, coalesce(st.reason, '') USING ERRCODE = 'VS503';
          END IF;
          INSERT INTO #{SCHEMA}.vs_transactions (origin, xid) VALUES (st.origin, pg_current_xact_id());
          PERFORM set_config('vs.tx_origin', st.origin::text, true);
          RETURN st.origin;
        END $$;

        -- Commit order without gaps (§6.3): seq taken under a lock held to the
        -- end of the commit.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_stamp() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          PERFORM pg_advisory_xact_lock(#{STAMP_LOCK});
          UPDATE #{SCHEMA}.vs_transactions SET seq = nextval('#{SCHEMA}.vs_seq'), at = clock_timestamp()
            WHERE origin = NEW.origin AND xid = NEW.xid AND seq IS NULL;
          PERFORM pg_notify('vs_committed', NEW.origin::text);
          RETURN NULL;
        END $$;
        DROP TRIGGER IF EXISTS vs_stamp ON #{SCHEMA}.vs_transactions;
        CREATE CONSTRAINT TRIGGER vs_stamp AFTER INSERT ON #{SCHEMA}.vs_transactions
          DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.seq IS NULL)
          EXECUTE FUNCTION #{SCHEMA}.vs_stamp();

        -- This node's positions as jsonb {origin: seq}.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_positions_json() RETURNS jsonb LANGUAGE sql STABLE AS $$
          SELECT coalesce(jsonb_object_agg(origin::text, seq), '{}') FROM #{SCHEMA}.vs_positions
        $$;

        -- What a peer learns on (re)connecting (§7.3).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_hello(p_epoch uuid, p_origin smallint) RETURNS jsonb
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE st vs_state;
        BEGIN
          SELECT * INTO st FROM vs_state;
          IF NOT FOUND THEN RETURN jsonb_build_object('status', 'uninitialized'); END IF;
          RETURN jsonb_build_object(
            'status', CASE WHEN st.epoch <> p_epoch THEN 'epoch' ELSE st.state END,
            'epoch', st.epoch, 'node', st.node, 'origin', st.origin,
            'positions', vs_positions_json(),
            'head', (SELECT max(seq) FROM vs_transactions WHERE origin = st.origin),
            'now', vs_now());
        END $$;

        -- A node joining through this one (§12.2): its new origin number.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_register(p_node text, p_conninfo text) RETURNS smallint
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE o smallint;
        BEGIN
          LOCK TABLE vs_nodes IN EXCLUSIVE MODE;
          SELECT coalesce(max(origin), 0) + 1 INTO o FROM vs_nodes;
          INSERT INTO vs_nodes (origin, node, conninfo) VALUES (o, p_node, p_conninfo);
          RETURN o;
        END $$;

        -- Deletes a row while applying (§9.4, §9.5): its children by RESTRICT or
        -- NO ACTION foreign keys go first (the delete wins; each node does it
        -- itself and records their tombstones), CASCADE and SET NULL ones by
        -- PostgreSQL as usual.
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_delete_row(p_tbl text, p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
        DECLARE fk record; cid uuid;
        BEGIN
          FOR fk IN
            SELECT c.conrelid::regclass::text AS child, a.attname AS col
            FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
            WHERE c.confrelid = p_tbl::regclass AND c.contype = 'f' AND c.confdeltype IN ('r', 'a') AND cardinality(c.conkey) = 1
              AND EXISTS (SELECT 1 FROM #{SCHEMA}.vs_tables t WHERE t.name = c.conrelid::regclass::text)
          LOOP
            FOR cid IN EXECUTE format('SELECT id FROM %s WHERE %I = $1', fk.child, fk.col) USING p_id LOOP
              PERFORM #{SCHEMA}.vs_delete_row(fk.child, cid);
            END LOOP;
          END LOOP;
          PERFORM set_config('vs.row', '{}', true);
          EXECUTE format('DELETE FROM %s WHERE id = $1', p_tbl) USING p_id;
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
          r jsonb; cols text; setlist text; col text; pid text; ptbl text; action "char"; pbase bigint; ptomb bigint; gone boolean;
        BEGIN
          SELECT t.life INTO tomb FROM #{SCHEMA}.vs_tombstones t WHERE t.tbl = p_num AND t.id = p_id;
          EXECUTE format('SELECT coalesce(__vs_sync__, ''{}'') FROM %s WHERE id = $1 FOR UPDATE', p_tbl) INTO s USING p_id;
          rowbase := coalesce((s->>'_')::bigint, 0);
          PERFORM set_config('vs.row_tbl', p_num::text, true);
          PERFORM set_config('vs.row_id', p_id::text, true);
          PERFORM set_config('vs.row_v', p_v::text, true);

          IF p_op = 'D' THEN
            -- the life the deleter saw, or an earlier one; not a later one (a restore)
            IF s IS NOT NULL AND rowbase <= coalesce(p_b, 0) THEN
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
            SELECT c.confrelid::regclass::text, c.confdeltype INTO ptbl, action
              FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
              WHERE c.conrelid = p_tbl::regclass AND c.contype = 'f' AND cardinality(c.conkey) = 1 AND a.attname = col;
            CONTINUE WHEN ptbl IS NULL;
            pbase := NULL; ptomb := NULL; gone := false;
            EXECUTE format('SELECT coalesce((__vs_sync__->>''_'')::bigint, 0) FROM %s WHERE id = $1', ptbl) INTO pbase USING pid::uuid;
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
                INSERT INTO #{SCHEMA}.vs_conflicts (kind, tbl, id, detail)
                  VALUES ('parent_deleted', p_tbl, p_id, jsonb_build_object('parent', ptbl, 'parent_id', pid, 'op', p_op));
                RETURN 'dropped';
              END IF;
            END IF;
          END LOOP;
          SELECT coalesce(jsonb_object_agg(key, value), '{}') INTO p_vals FROM jsonb_each(p_vals) WHERE key NOT LIKE '^%';

          IF s IS NOT NULL AND p_op = 'I' AND p_v > rowbase THEN
            -- a later life (a restore) arriving before the delete of this one:
            -- this life ends as a delete would end it (its children with it),
            -- then the later one is inserted
            PERFORM #{SCHEMA}.vs_delete_row(p_tbl, p_id);
            INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v) VALUES (p_num, p_id, rowbase, p_v)
              ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
            s := NULL;
          END IF;

          IF s IS NULL THEN
            r := p_vals || jsonb_build_object('id', p_id, '__vs_sync__', jsonb_build_object('_', p_v));
            PERFORM set_config('vs.row', r::text, true);
            SELECT string_agg(quote_ident(key), ', ') INTO cols FROM jsonb_object_keys(r) key;
            EXECUTE format('INSERT INTO %s (%s) SELECT %s FROM jsonb_populate_record(NULL::%s, $1)', p_tbl, cols, cols, p_tbl) USING r;
            RETURN 'applied';
          END IF;

          -- the same life: each column by last write wins
          FOR k, val IN SELECT * FROM jsonb_each(p_vals) LOOP
            lv := coalesce((s->>k)::bigint, rowbase);
            IF p_v > lv THEN
              win := win || jsonb_build_object(k, val);
              s := s || jsonb_build_object(k, p_v);
            ELSIF p_v < lv THEN
              INSERT INTO #{SCHEMA}.vs_conflicts (kind, tbl, id, detail)
                VALUES ('overwritten', p_tbl, p_id, jsonb_build_object('column', k, 'lost', val, 'lost_version', p_v, 'kept_version', lv));
            END IF;
          END LOOP;
          IF win = '{}' THEN RETURN 'stale'; END IF;
          r := win || jsonb_build_object('__vs_sync__', s);
          PERFORM set_config('vs.row', r::text, true);
          SELECT string_agg(format('%I = (x.p).%I', key, key), ', ') INTO setlist FROM jsonb_object_keys(r) key;
          EXECUTE format('UPDATE %s AS d SET %s FROM (SELECT jsonb_populate_record(NULL::%s, $1) AS p) x WHERE d.id = $2', p_tbl, setlist, p_tbl)
            USING r, p_id;
          RETURN 'applied';
        END $$;

        -- A column's value from a blob: the column's type decides how (§7.4).
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_blob_value(p_tbl text, p_col text, b bytea) RETURNS jsonb
        LANGUAGE plpgsql STABLE AS $$
        DECLARE ty text;
        BEGIN
          SELECT format_type(a.atttypid, NULL) INTO ty FROM pg_attribute a
            WHERE a.attrelid = p_tbl::regclass AND a.attname = p_col AND NOT a.attisdropped;
          IF ty = 'bytea' THEN RETURN to_jsonb(b); END IF;
          IF ty IN ('json', 'jsonb') THEN RETURN convert_from(b, 'UTF8')::jsonb; END IF;
          RETURN to_jsonb(convert_from(b, 'UTF8'));
        END $$;

        -- Applies a batch of transactions from a peer (§7.4), in one
        -- transaction; returns this node's positions.
        -- batch: {"txs": [{"origin", "seq", "xid", "at", "changes": [{"t", "id", "op", "v", "vals", "blobs"}]}]}
        CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_apply(p_epoch uuid, p_batch jsonb, p_blobs bytea[])
        RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
        DECLARE
          st vs_state; tx jsonb; ch jsonb; o smallint; pos bigint; num smallint; vals jsonb; k text; val jsonb;
          res text; applied int := 0; held int := 0; cols int2[]; small jsonb; attn int2; h vs_held;
          missing text;
        BEGIN
          SELECT * INTO st FROM vs_state;
          IF NOT FOUND OR st.epoch <> p_epoch THEN
            RETURN jsonb_build_object('status', 'epoch');
          END IF;
          IF st.state <> 'active' THEN
            RETURN jsonb_build_object('status', st.state, 'reason', st.reason);
          END IF;

          -- a table or column this node doesn't have: pause (§13), before applying anything
          SELECT string_agg(DISTINCT m, ', ') INTO missing FROM (
            SELECT c->>'t' AS m FROM jsonb_array_elements(p_batch->'txs') t, jsonb_array_elements(t->'changes') c
              WHERE NOT EXISTS (SELECT 1 FROM vs_tables WHERE name = c->>'t')
            UNION
            SELECT (c->>'t') || '.' || key FROM jsonb_array_elements(p_batch->'txs') t, jsonb_array_elements(t->'changes') c,
                   jsonb_object_keys(coalesce(c->'vals', '{}') || coalesce(c->'blobs', '{}')) key
              WHERE EXISTS (SELECT 1 FROM vs_tables WHERE name = c->>'t')
                AND NOT EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = (c->>'t')::regclass AND a.attname = ltrim(key, '^') AND NOT a.attisdropped)
          ) x;
          IF missing IS NOT NULL THEN
            RETURN jsonb_build_object('status', 'paused', 'reason', 'unknown: ' || missing, 'positions', vs_positions_json());
          END IF;

          PERFORM set_config('vs.applying', 'on', true);
          FOR tx IN SELECT * FROM jsonb_array_elements(p_batch->'txs') LOOP
            o := (tx->>'origin')::smallint;
            SELECT p.seq INTO pos FROM vs_positions p WHERE p.origin = o;
            CONTINUE WHEN pos IS NOT NULL AND (tx->>'seq')::bigint <= pos;   -- already here

            INSERT INTO vs_transactions (origin, xid, seq, at)
              VALUES (o, (tx->>'xid')::xid8, (tx->>'seq')::bigint, (tx->>'at')::timestamptz);
            FOR ch IN SELECT * FROM jsonb_array_elements(tx->'changes') LOOP
              SELECT t.num INTO num FROM vs_tables t WHERE t.name = ch->>'t';
              vals := coalesce(ch->'vals', '{}');
              FOR k, val IN SELECT * FROM jsonb_each(coalesce(ch->'blobs', '{}')) LOOP
                vals := vals || jsonb_build_object(k, vs_blob_value(ch->>'t', k, p_blobs[(val #>> '{}')::int]));
              END LOOP;
              BEGIN
                res := vs_apply_change(ch->>'t', num, (ch->>'id')::uuid, (ch->>'op')::"char", (ch->>'v')::bigint, (ch->>'b')::bigint, vals);
              EXCEPTION WHEN foreign_key_violation THEN
                res := 'held';
              END;
              IF res = 'held' THEN
                INSERT INTO vs_held (origin, seq, tbl, id, op, v, b, vals, reason)
                  VALUES (o, (tx->>'seq')::bigint, ch->>'t', (ch->>'id')::uuid, (ch->>'op')::"char", (ch->>'v')::bigint, (ch->>'b')::bigint, vals, 'waiting');
                held := held + 1;
              ELSE
                applied := applied + 1;
              END IF;
              -- the relay copy (§7.5): small values copied, large ones by reference
              cols := '{}'; small := '{}';
              FOR k, val IN SELECT * FROM jsonb_each(vals) LOOP
                SELECT a.attnum INTO attn FROM pg_attribute a WHERE a.attrelid = (ch->>'t')::regclass AND a.attname = ltrim(k, '^');
                IF k LIKE '^%' THEN small := small || jsonb_build_object('^' || attn::text, val); CONTINUE; END IF;
                cols := cols || attn;
                IF ch->'blobs' IS NULL OR NOT (ch->'blobs') ? k THEN small := small || jsonb_build_object(attn::text, val); END IF;
              END LOOP;
              INSERT INTO vs_changes (origin, xid, n, tbl, id, op, v, b, cols, vals)
                VALUES (o, (tx->>'xid')::xid8, nextval('vs_n'), num, (ch->>'id')::uuid, (ch->>'op')::"char", (ch->>'v')::bigint, (ch->>'b')::bigint,
                        CASE WHEN ch->>'op' = 'D' THEN NULL ELSE cols END, CASE WHEN ch->>'op' = 'D' THEN NULL ELSE small END);
            END LOOP;
            INSERT INTO vs_positions (origin, seq) VALUES (o, (tx->>'seq')::bigint)
              ON CONFLICT (origin) DO UPDATE SET seq = greatest(vs_positions.seq, EXCLUDED.seq);
          END LOOP;

          -- held changes whose row or parent may have arrived
          FOR h IN SELECT * FROM vs_held ORDER BY hid LOOP
            BEGIN
              SELECT t.num INTO num FROM vs_tables t WHERE t.name = h.tbl;
              res := vs_apply_change(h.tbl, num, h.id, h.op, h.v, h.b, h.vals);
            EXCEPTION WHEN foreign_key_violation THEN
              res := 'held';
            END;
            IF res <> 'held' THEN DELETE FROM vs_held WHERE hid = h.hid; END IF;
          END LOOP;

          RETURN jsonb_build_object('status', 'ok', 'applied', applied, 'held', held,
            'positions', vs_positions_json(),
            'head', (SELECT max(seq) FROM vs_transactions WHERE origin = st.origin),
            'now', vs_now());
        END $$;
      SQL
    end
  end
end
