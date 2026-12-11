# Attaches replication to tables (§6.1): the __vs_sync__ column and a capture
# trigger whose function is generated per table, with the table's columns
# written out (no dynamic SQL on the write path).
module VueScaffold
  module Replication
    module Attach
      module_function

      # Every table with a single uuid primary key `id`, in the given schemas
      # (default: all but PostgreSQL's and the gem's replication tables),
      # except `local` ("schema.table" names).
      def candidates(conn, schemas: nil, local: [])
        rows = conn.select_rows(<<~SQL)
          SELECT n.nspname || '.' || c.relname
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_constraint k ON k.conrelid = c.oid AND k.contype = 'p'
          JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = k.conkey[1]
          WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition
            AND array_length(k.conkey, 1) = 1 AND a.attname = 'id' AND a.atttypid = 'uuid'::regtype
            AND n.nspname NOT IN ('pg_catalog', 'information_schema')
            AND NOT (n.nspname = '#{SCHEMA}' AND c.relname LIKE 'vs\\_%')
          ORDER BY 1
        SQL
        names = rows.map(&:first)
        names = names.select { |name| schemas.include?(name.split('.').first) } if schemas
        names - local
      end

      # Attaches (or re-attaches, after a migration) one table. Its parents
      # (foreign keys) must have their __vs_sync__ column first:
      # Replication.attach_all! adds every table's before generating triggers.
      def attach!(conn, table, local_columns: [])
        num = register(conn, table, local_columns)
        add_column!(conn, table)
        conn.execute(function_sql(conn, table, num, local_columns))
        conn.execute(<<~SQL)
          DROP TRIGGER IF EXISTS zz_vs_replicate ON #{table};
          CREATE TRIGGER zz_vs_replicate BEFORE INSERT OR UPDATE OR DELETE ON #{table}
            FOR EACH ROW EXECUTE FUNCTION #{SCHEMA}.vs_capture_#{num}();
        SQL
        num
      end

      def add_column!(conn, table) = conn.execute("ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS __vs_sync__ jsonb")

      # Single-column foreign keys to replicated tables: [column, attnum, parent table, ON DELETE action].
      def parents(conn, table)
        conn.select_rows(<<~SQL).map { |name, num, parent, action| [ name, num.to_i, parent, action ] }
          SELECT a.attname, a.attnum, c.confrelid::regclass::text, c.confdeltype
          FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
          WHERE c.conrelid = #{conn.quote(table)}::regclass AND c.contype = 'f' AND cardinality(c.conkey) = 1
            AND EXISTS (SELECT 1 FROM pg_attribute p WHERE p.attrelid = c.confrelid AND p.attname = '__vs_sync__' AND NOT p.attisdropped)
        SQL
      end

      def detach!(conn, table)
        num = conn.select_value("SELECT num FROM #{SCHEMA}.vs_tables WHERE name = #{conn.quote(table)}")
        return unless num
        conn.execute("DROP TRIGGER IF EXISTS zz_vs_replicate ON #{table}")
        conn.execute("DROP FUNCTION IF EXISTS #{SCHEMA}.vs_capture_#{num}()")
      end

      def register(conn, table, local_columns)
        num = conn.select_value("SELECT num FROM #{SCHEMA}.vs_tables WHERE name = #{conn.quote(table)}")
        locals = "ARRAY[#{local_columns.map { |c| conn.quote(c.to_s) }.join(', ')}]::text[]"
        if num
          conn.execute("UPDATE #{SCHEMA}.vs_tables SET local_columns = #{locals} WHERE num = #{num}")
          return num.to_i
        end
        conn.select_value(<<~SQL).to_i
          INSERT INTO #{SCHEMA}.vs_tables (num, name, local_columns)
          VALUES ((SELECT coalesce(max(num), 0) + 1 FROM #{SCHEMA}.vs_tables), #{conn.quote(table)}, #{locals})
          RETURNING num
        SQL
      end

      # The replicated columns: [name, attnum], without id, __vs_sync__,
      # generated columns and the local ones.
      def columns(conn, table, local_columns)
        conn.select_rows(<<~SQL).map { |name, num| [ name, num.to_i ] }.reject { |name, _| local_columns.map(&:to_s).include?(name) }
          SELECT a.attname, a.attnum FROM pg_attribute a
          WHERE a.attrelid = #{conn.quote(table)}::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND a.attgenerated = '' AND a.attname NOT IN ('id', '__vs_sync__')
          ORDER BY a.attnum
        SQL
      end

      def function_sql(conn, table, num, local_columns)
        cols = columns(conn, table, local_columns)
        fks = parents(conn, table).select { |name, _, _, _| cols.any? { |c, _| c == name } }
        q = ->(name) { conn.quote_column_name(name) }
        small = ->(name, attnum) { "IF NEW.#{q[name]} IS NULL OR pg_column_size(NEW.#{q[name]}) < #{Schema::LARGE} THEN vals := vals || jsonb_build_object('#{attnum}', NEW.#{q[name]}); END IF;" }
        # the life of the parent row the writer sees through a foreign key (§9.5)
        parent = lambda do |name|
          fk = fks.find { |c, _, _, _| c == name } or return ''
          "IF NEW.#{q[name]} IS NOT NULL THEN SELECT coalesce((p.__vs_sync__->>'_')::bigint, 0) INTO pb FROM #{fk[2]} p WHERE p.id = NEW.#{q[name]}; " \
            "vals := vals || jsonb_build_object('^#{fk[1]}', coalesce(pb, 0)); END IF;"
        end
        unchanged = cols.map { |name, _| "NEW.#{q[name]} IS NOT DISTINCT FROM OLD.#{q[name]}" }.join(' AND ')
        unchanged = 'true' if unchanged.empty?
        # an insert logs every column: its column list is fixed, and when none of
        # its values is large (nearly always) one jsonb_build_object makes them all
        all_cols = "'{#{cols.map(&:last).join(',')}}'::int2[]"
        all_small = cols.map { |name, _| "(NEW.#{q[name]} IS NULL OR pg_column_size(NEW.#{q[name]}) < #{Schema::LARGE})" }.join(' AND ')
        all_small = 'true' if all_small.empty?
        build_all = cols.empty? ? "'{}'::jsonb" : "jsonb_build_object(#{cols.map { |name, attnum| "'#{attnum}', NEW.#{q[name]}" }.join(', ')})"
        parents_all = fks.map { |name, _, _, _| parent[name] }.join(' ')
        on_insert = <<~PLPGSQL.strip
          cols := #{all_cols};
                IF #{all_small} THEN
                  vals := #{build_all};
                ELSE
                  #{cols.map { |name, attnum| small[name, attnum] }.join("\n          ")}
                END IF;
                #{parents_all}
        PLPGSQL
        on_update = cols.map do |name, attnum|
          "IF NEW.#{q[name]} IS DISTINCT FROM OLD.#{q[name]} THEN cols := cols || #{attnum}::int2; s := s || jsonb_build_object(#{conn.quote(name)}, v); " \
            "#{small[name, attnum]} #{parent[name]} END IF;"
        end.join("\n      ")
        keep_old = cols.map { |name, _| "IF NOT r ? #{conn.quote(name)} THEN NEW.#{q[name]} := OLD.#{q[name]}; END IF;" }.join("\n          ")
        # a side effect of an apply (another table's trigger, a cascade) changes
        # only local columns, and SET NULL foreign keys (each node's cascade)
        set_null = fks.select { |_, _, _, action| %w[n d].include?(action) }.map(&:first)
        all_old = cols.reject { |name, _| set_null.include?(name) }.map { |name, _| "NEW.#{q[name]} := OLD.#{q[name]};" }.join(' ')
        <<~SQL
          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_capture_#{num}() RETURNS trigger LANGUAGE plpgsql AS $fn$
          DECLARE
            o smallint; v bigint; b bigint; tv bigint; pb bigint; s jsonb; r jsonb; cols int2[] := '{}'; vals jsonb := '{}';
          BEGIN
            IF current_setting('vs.applying', true) = 'on' THEN
              -- applying a peer's change: nothing logged, and the row ends up
              -- exactly as the change says, whatever other triggers did (§9.9)
              IF current_setting('vs.row_tbl', true) IS DISTINCT FROM '#{num}' OR current_setting('vs.row_id', true) IS DISTINCT FROM coalesce(NEW.id, OLD.id)::text THEN
                -- a side effect: the same on every node, so kept local
                IF TG_OP = 'DELETE' THEN
                  INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v)
                    VALUES (#{num}, OLD.id, coalesce((OLD.__vs_sync__->>'_')::bigint, 0), greatest(current_setting('vs.row_v')::bigint, #{SCHEMA}.vs_sync_max(OLD.__vs_sync__)))
                    ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
                  RETURN OLD;
                ELSIF TG_OP = 'UPDATE' THEN
                  #{all_old}
                  NEW.__vs_sync__ := OLD.__vs_sync__;
                END IF;
                RETURN NEW;
              END IF;
              IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
              r := current_setting('vs.row')::jsonb;
              NEW := jsonb_populate_record(NEW, r);
              IF TG_OP = 'UPDATE' THEN
                #{keep_old}
              END IF;
              RETURN NEW;
            END IF;

            IF TG_OP = 'UPDATE' THEN
              IF #{unchanged} THEN RETURN NEW; END IF;
            END IF;
            o := nullif(current_setting('vs.tx_origin', true), '')::smallint;
            IF o IS NULL THEN
              o := #{SCHEMA}.vs_tx();
              IF o IS NULL THEN RETURN coalesce(NEW, OLD); END IF;
            END IF;

            IF TG_OP = 'DELETE' THEN
              v := greatest(((floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint - #{Schema::EPOCH_MS}) << 20), ((coalesce(#{SCHEMA}.vs_sync_max(OLD.__vs_sync__), 0) >> 10) + 1) << 10) | o;
              b := coalesce((OLD.__vs_sync__->>'_')::bigint, 0);
              INSERT INTO #{SCHEMA}.vs_changes (origin, xid, n, tbl, id, op, v, b) VALUES (o, pg_current_xact_id(), nextval('#{SCHEMA}.vs_n'), #{num}, OLD.id, 'D', v, b);
              INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v) VALUES (#{num}, OLD.id, b, v)
                ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
              RETURN OLD;
            ELSIF TG_OP = 'INSERT' THEN
              SELECT t.v INTO tv FROM #{SCHEMA}.vs_tombstones t WHERE t.tbl = #{num} AND t.id = NEW.id;
              v := greatest(((floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint - #{Schema::EPOCH_MS}) << 20), ((coalesce(tv, 0) >> 10) + 1) << 10) | o;
              b := v;
              #{on_insert}
              NEW.__vs_sync__ := jsonb_build_object('_', v);
            ELSE
              s := coalesce(OLD.__vs_sync__, '{}');
              v := greatest(((floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint - #{Schema::EPOCH_MS}) << 20), ((coalesce(#{SCHEMA}.vs_sync_max(s), 0) >> 10) + 1) << 10) | o;
              b := coalesce((s->>'_')::bigint, 0);
              #{on_update}
              IF cardinality(cols) = 0 THEN RETURN NEW; END IF;
              NEW.__vs_sync__ := s;
            END IF;
            INSERT INTO #{SCHEMA}.vs_changes (origin, xid, n, tbl, id, op, v, b, cols, vals)
              VALUES (o, pg_current_xact_id(), nextval('#{SCHEMA}.vs_n'), #{num}, NEW.id, left(TG_OP, 1), v, b, cols, vals);
            RETURN NEW;
          END $fn$;
        SQL
      end
    end
  end
end
