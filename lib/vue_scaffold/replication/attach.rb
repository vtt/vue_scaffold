# Attaches replication to tables (§6.1): the __vs_sync__ column and a capture
# trigger whose function is generated per table, with the table's columns
# written out (no dynamic SQL on the write path).
module VueScaffold
  module Replication
    module Attach
      module_function

      # Job backends' own tables: local always (§14: the backend stays local).
      JOB_BACKENDS = /\A(skiplock\.|public\.(solid_queue_|good_job))/

      # Every table with a single uuid primary key `id`, in the given schemas
      # (default: all but PostgreSQL's and the gem's replication tables),
      # except `local` ("schema.table" names) and job backends' tables.
      # Every table's columns as the catalog has them (migrating: before and
      # after a schema change): { oid => [ "schema.table", "attnum name type, ..." ] }
      def signature(conn)
        conn.select_rows(<<~SQL).to_h { |oid, name, columns| [ oid.to_i, [ name, columns.to_s ] ] }
          SELECT c.oid::bigint, n.nspname || '.' || c.relname,
                 string_agg(a.attnum || ' ' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum)
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
          LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
          WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'
            AND NOT (n.nspname = '#{SCHEMA}' AND c.relname LIKE 'vs\\_%')
          GROUP BY 1, 2
        SQL
      end

      # The tables changed since `before` (a signature): new, renamed, or their
      # columns' names or types (a dropped table: nothing to attach)
      def changed_tables(conn, before)
        signature(conn).filter_map { |oid, now| now.first if before[oid] != now }
      end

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
        names.reject { |name| name.match?(JOB_BACKENDS) } - local
      end

      # Attaches (or re-attaches, after a migration) one table. Its parents
      # (foreign keys) must have their __vs_sync__ column first:
      # Replication.attach_all! adds every table's before generating triggers.
      # unique_opt_out: unique indexes settled after the fact, not claimed
      # (§10, vs_unique_after_the_fact): "schema.index" names, or :all.
      # column_groups: [[columns]] won or lost together (§9.2; every multi-column
      # CHECK constraint is one too); jsonb_whole: jsonb columns kept as one
      # value (every other jsonb column is merged by key, §9.3). quiet_columns:
      # differing alone, no conflict logged (§9.7; updated_at, lock_version always);
      # quiet_when_set: the same while both sides have a value (one NULL: a conflict).
      def attach!(conn, table, local_columns: [], dispatch: true, unique_opt_out: [], column_groups: [], jsonb_whole: [], quiet_columns: [], quiet_when_set: [])
        num = register(conn, table, local_columns)
        add_column!(conn, table)
        mark!(conn, table, num)
        rebase_columns!(conn, table, num)
        follow_renames!(conn, table, num)
        follow_type_changes!(conn, table, num)
        configure_columns!(conn, table, num, local_columns, column_groups, jsonb_whole)
        conn.execute("UPDATE #{SCHEMA}.vs_tables SET quiet_columns = ARRAY[#{quiet_columns.map { |c| conn.quote(c.to_s) }.join(', ')}]::text[], " \
                     "quiet_when_set = ARRAY[#{quiet_when_set.map { |c| conn.quote(c.to_s) }.join(', ')}]::text[] WHERE num = #{num}") # (differing alone: no conflict, §9.7)
        opt_out = unique_opt_out == :all ? Uniques.indexes(conn, table).map(&:name) : Array(unique_opt_out).map(&:to_s)
        ixs = Uniques.indexes(conn, table, opt_out: opt_out)
        follow_index_renames!(conn, num, ixs)
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_tables SET unique_opt_out = ARRAY[#{opt_out.map { |n| conn.quote(n) }.join(', ')}]::text[],
            claimed = #{ixs.any?(&:claimed)}, unique_guard = #{ixs.any?} WHERE num = #{num}
        SQL
        add_column!(conn, table)
        # every foreign key single-column to a replicated table's id: the
        # parent check covers them, no subtransaction per applied change (§9.5);
        # one to another column (translations.code -> languages.code) isn't
        guard = conn.select_value(<<~SQL)
          SELECT EXISTS (
            SELECT 1 FROM pg_constraint c WHERE c.conrelid = #{conn.quote(table)}::regclass AND c.contype = 'f' AND c.conparentid = 0
              AND (cardinality(c.conkey) <> 1 OR NOT EXISTS (SELECT 1 FROM pg_attribute p WHERE p.attrelid = c.confrelid AND p.attname = '__vs_sync__' AND NOT p.attisdropped)
                   OR NOT coalesce(c.confkey[1] = (SELECT r.attnum FROM pg_attribute r WHERE r.attrelid = c.confrelid AND r.attname = 'id' AND NOT r.attisdropped), false)))
        SQL
        conn.execute("UPDATE #{SCHEMA}.vs_tables SET fk_guard = #{[ true, 't', 'true' ].include?(guard)} WHERE num = #{num}")
        conn.execute(function_sql(conn, table, num, local_columns))
        conn.execute(<<~SQL)
          DROP TRIGGER IF EXISTS zz_vs_replicate ON #{table};
          CREATE TRIGGER zz_vs_replicate BEFORE INSERT OR UPDATE OR DELETE ON #{table}
            FOR EACH ROW EXECUTE FUNCTION #{SCHEMA}.vs_capture_#{num}();
          DROP TRIGGER IF EXISTS _vs_log ON #{table};
          CREATE TRIGGER _vs_log AFTER INSERT OR UPDATE OR DELETE ON #{table}
            FOR EACH ROW EXECUTE FUNCTION #{SCHEMA}.vs_log_#{num}();
        SQL
        dispatch!(conn) if dispatch
        num
      end

      # Foreign keys of replicated tables with no index on their columns (as
      # the index's first columns, any order; an invalid index doesn't count,
      # nor a partial one unless only on the key being set: `col IS NOT NULL`,
      # which the delete's lookup `col = $1` implies): each delete of a parent row, here or applied from a
      # peer, then scans the whole child table, for PostgreSQL's ON DELETE
      # action and for vs_delete_row's (§9.4). Slow catch-ups after a split
      # grow slower as the table grows (found by the soak test). Returns
      # [[table, [columns], parent]].
      def unindexed_foreign_keys(conn)
        conn.select_rows(<<~SQL).map { |table, cols, parent| [ table, PG::TextDecoder::Array.new.decode(cols), parent ] }
          SELECT #{SCHEMA}.vs_table_name(c.conrelid), array_agg(a.attname ORDER BY k.n), #{SCHEMA}.vs_table_name(c.confrelid)
          FROM pg_constraint c
          JOIN #{SCHEMA}.vs_tables t ON t.name = #{SCHEMA}.vs_table_name(c.conrelid)
          CROSS JOIN LATERAL unnest(c.conkey) WITH ORDINALITY k(attnum, n)
          JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum
          WHERE c.contype = 'f' AND c.conparentid = 0
            AND NOT EXISTS (
              SELECT 1 FROM pg_index i
              WHERE i.indrelid = c.conrelid AND i.indisvalid
                AND (i.indpred IS NULL OR (cardinality(c.conkey) = 1
                  AND pg_get_expr(i.indpred, i.indrelid) = format('(%I IS NOT NULL)', (SELECT p.attname FROM pg_attribute p WHERE p.attrelid = c.conrelid AND p.attnum = c.conkey[1]))))
                AND (string_to_array(i.indkey::text, ' ')::smallint[])[1:cardinality(c.conkey)] @> c.conkey
                AND (string_to_array(i.indkey::text, ' ')::smallint[])[1:cardinality(c.conkey)] <@ c.conkey)
          GROUP BY c.oid, c.conrelid, c.confrelid
          ORDER BY 1, 2
        SQL
      end

      # "table (columns) -> parent" for each, for messages.
      def describe_foreign_keys(keys) = keys.map { |table, cols, parent| "#{table} (#{cols.join(', ')}) -> #{parent}" }.join('; ')

      # The table's merged jsonb columns and its column groups, in vs_tables.
      def configure_columns!(conn, table, num, local_columns, declared, whole)
        replicated = columns(conn, table, local_columns).map(&:first)
        types = column_types(conn, table)
        merged = replicated.select { |c| types[c] == 'jsonb' } - whole.map(&:to_s)
        checks = conn.select_rows(<<~SQL).map { |(names)| PG::TextDecoder::Array.new.decode(names) }
          SELECT array_agg(a.attname ORDER BY a.attnum) FROM pg_constraint c
          JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = ANY(c.conkey)
          WHERE c.conrelid = #{conn.quote(table)}::regclass AND c.contype = 'c' AND cardinality(c.conkey) > 1
          GROUP BY c.oid, c.conname ORDER BY c.conname
        SQL
        # groups that share a column are one group; a grouped column isn't merged by key
        groups = []
        (declared.map { |g| g.map(&:to_s) } + checks).each do |g|
          g &= replicated
          next if g.size < 2
          joined = groups.select { |other| (other & g).any? }
          groups -= joined
          groups << (joined.flatten + g).uniq
        end
        # in the table's column order, each group and the list: the same on
        # every node, whatever order its constraints were made in (a node
        # copied by pg_dump makes them by name; the consistency check compares)
        groups = groups.map { |g| g.sort_by { |column| replicated.index(column) } }.sort_by { |g| replicated.index(g.first) }
        merged -= groups.flatten
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_tables SET groups = #{conn.quote(JSON.generate(groups))}::jsonb,
            merge_columns = ARRAY[#{merged.map { |c| conn.quote(c) }.join(', ')}]::text[] WHERE num = #{num}
        SQL
      end

      # Foreign keys from these tables to tables that aren't replicated: their
      # rows would point at different things on each node (§4).
      # (among: the tables replicated, which they may reference; the tables themselves by default)
      def local_references(conn, tables, among = tables)
        tables.flat_map do |table|
          conn.select_rows(<<~SQL).map { |(parent)| [ table, parent ] }
            SELECT n.nspname || '.' || p.relname FROM pg_constraint c
            JOIN pg_class p ON p.oid = c.confrelid JOIN pg_namespace n ON n.oid = p.relnamespace
            WHERE c.conrelid = #{conn.quote(table)}::regclass AND c.contype = 'f' AND c.conparentid = 0
          SQL
        end.reject { |_, parent| among.include?(parent) }
      end

      def add_column!(conn, table) = conn.execute("ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS __vs_sync__ jsonb")

      # Single-column foreign keys to replicated tables: [column, attnum, parent table, ON DELETE action].
      # Single-column foreign keys to a replicated table's id (§9.5: the parent
      # life a write saw); keys to other columns are left to fk_guard.
      def parents(conn, table)
        conn.select_rows(<<~SQL).map { |name, num, parent, action| [ name, num.to_i, parent, action ] }
          SELECT a.attname, a.attnum, #{SCHEMA}.vs_table_name(c.confrelid), c.confdeltype
          FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
          WHERE c.conrelid = #{conn.quote(table)}::regclass AND c.contype = 'f' AND c.conparentid = 0 AND cardinality(c.conkey) = 1
            AND EXISTS (SELECT 1 FROM pg_attribute p WHERE p.attrelid = c.confrelid AND p.attname = '__vs_sync__' AND NOT p.attisdropped)
            AND c.confkey[1] = (SELECT r.attnum FROM pg_attribute r WHERE r.attrelid = c.confrelid AND r.attname = 'id' AND NOT r.attisdropped)
        SQL
      end

      def detach!(conn, table)
        num = conn.select_value("SELECT num FROM #{SCHEMA}.vs_tables WHERE name = #{conn.quote(table)}")
        return unless num
        %w[zz_vs_replicate _vs_log].each { |t| conn.execute("DROP TRIGGER IF EXISTS #{t} ON #{table}") }
        %W[vs_capture_#{num} vs_log_#{num}].each { |f| conn.execute("DROP FUNCTION IF EXISTS #{SCHEMA}.#{f}()") }
      end

      # Functions dispatching on a table's number to static statements, one
      # branch per attached table, so applying a change uses cached plans
      # rather than planning dynamic SQL each time (§7.4). Regenerated after
      # every attach. A row from its jsonb: jsonb_populate_record in FROM,
      # once a row; as a subquery's column ((x.p).col) the planner flattens
      # it into a call per column (found: 65 ms a row at 500 columns).
      def dispatch!(conn)
        decode = ->(a) { PG::TextDecoder::Array.new.decode(a.to_s) }
        rows = conn.select_rows("SELECT num, name, local_columns, unique_opt_out FROM #{SCHEMA}.vs_tables ORDER BY num").select do |_, name, _, _|
          [ true, 't', 'true' ].include?(conn.select_value("SELECT to_regclass(#{conn.quote(name)}) IS NOT NULL"))
        end
        tables = rows.map { |num, name, locals, _| [ num.to_i, name, columns(conn, name, decode[locals]).map(&:first) ] }
        unique_tables = rows.map { |num, name, _, opt_out| [ num.to_i, name, decode[opt_out] ] }
        conn.execute(Uniques.dispatch_sql(conn, unique_tables))
        q = ->(name) { conn.quote_column_name(name) }
        branch = lambda do |&body|
          tables.map.with_index { |(num, name, cols), i| "#{i.zero? ? 'IF' : 'ELSIF'} p_tbl = #{num} THEN\n#{body.call(name, cols)}" }.join("\n") + (tables.empty? ? '' : "\nEND IF;")
        end
        conn.execute(<<~SQL)
          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_row_sync(p_tbl smallint, p_id uuid) RETURNS jsonb LANGUAGE plpgsql AS $fn$
          DECLARE s jsonb;
          BEGIN
            #{branch.call { |name, _| "  SELECT coalesce(__vs_sync__, '{}') INTO s FROM #{name} WHERE id = p_id FOR UPDATE;" }}
            RETURN s;
          END $fn$;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_row_json(p_tbl smallint, p_id uuid) RETURNS jsonb LANGUAGE plpgsql AS $fn$
          DECLARE j jsonb;
          BEGIN
            #{branch.call { |name, _| "  SELECT to_jsonb(t) INTO j FROM #{name} t WHERE id = p_id;" }}
            RETURN j;
          END $fn$;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_life(p_tbl smallint, p_id uuid) RETURNS bigint LANGUAGE plpgsql AS $fn$
          DECLARE l bigint;
          BEGIN
            #{branch.call { |name, _| "  SELECT coalesce((__vs_sync__->>'_')::bigint, 0) INTO l FROM #{name} WHERE id = p_id;" }}
            RETURN l;
          END $fn$;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_insert_row(p_tbl smallint, r jsonb) RETURNS boolean LANGUAGE plpgsql AS $fn$
          BEGIN
            #{branch.call do |name, cols|
              list = ([ 'id', '__vs_sync__' ] + cols).map { |c| q[c] }
              "  IF NOT r ?& ARRAY[#{cols.map { |c| conn.quote(c) }.join(', ')}]::text[] THEN RETURN false; END IF;\n" \
                "  INSERT INTO #{name} (#{list.join(', ')}) SELECT #{list.map { |c| "p.#{c}" }.join(', ')} FROM jsonb_populate_record(NULL::#{name}, r) p;"
            end}
            RETURN true;
          END $fn$;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_update_row(p_tbl smallint, p_id uuid, r jsonb) RETURNS void LANGUAGE plpgsql AS $fn$
          BEGIN
            #{branch.call do |name, cols|
              sets = cols.map { |c| "#{q[c]} = CASE WHEN r ? #{conn.quote(c)} THEN p.#{q[c]} ELSE d.#{q[c]} END" }
              sets << '__vs_sync__ = p.__vs_sync__'
              "  UPDATE #{name} AS d SET #{sets.join(', ')} FROM jsonb_populate_record(NULL::#{name}, r) p WHERE d.id = p_id;"
            end}
          END $fn$;

          REVOKE ALL ON FUNCTION #{SCHEMA}.vs_row_sync(smallint, uuid), #{SCHEMA}.vs_row_json(smallint, uuid), #{SCHEMA}.vs_life(smallint, uuid),
            #{SCHEMA}.vs_insert_row(smallint, jsonb), #{SCHEMA}.vs_update_row(smallint, uuid, jsonb),
            #{SCHEMA}.vs_keys(smallint, jsonb, boolean), #{SCHEMA}.vs_key_owner(text, jsonb), #{SCHEMA}.vs_key_version(text, jsonb) FROM PUBLIC;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_attnums(p_tbl smallint) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $fn$
            SELECT CASE p_tbl WHEN -1 THEN NULL::jsonb #{tables.map { |num, name, _| "WHEN #{num} THEN #{conn.quote(JSON.generate(attnums(conn, num, name)))}::jsonb" }.join(' ')} END
          $fn$;
        SQL
      end

      # A table's column names to numbers (vs_attnums), with the old names of
      # columns renamed here (§13): a change still naming one (a node not
      # migrated yet) is known, not paused; vs_apply_one renames its values.
      def attnums(conn, num, table)
        map = conn.select_rows("SELECT attname, attnum FROM pg_attribute WHERE attrelid = #{conn.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped")
                  .to_h { |n, a| [ n, a.to_i ] }
        renamed = JSON.parse(conn.select_value("SELECT renamed::text FROM #{SCHEMA}.vs_tables WHERE num = #{num.to_i}") || '{}')
        renamed.each { |old, new| map[old] ||= map[new] if map.key?(new) }
        map
      end

      # Columns renamed since the last attach (§13), found by number: each
      # row's versions (__vs_sync__, by name) moved to the new name, on this
      # node as on every other (each migrates its own), so the column's
      # history goes on (left under the old name, an older write won over a
      # newer: found probing renames, two nodes apart for good); the old name
      # kept (vs_tables.renamed) for changes still naming it. The app's own
      # triggers are off for that update (nothing of theirs runs: updated_at
      # untouched), and so are the gem's (not a write to replicate). An old
      # name a column has again (added since) is no longer renamed.
      # A dropped column's versions go too, the same way: a node that applied
      # a write to it before its own drop kept the version, one that got the
      # write after (the column left out) never had it; the rows differed for
      # good (found by the check soak).
      # This database, as attnames and atttypes record where they were taken
      HERE = "(SELECT system_identifier FROM pg_control_system())::text || '/' || " \
             "(SELECT oid FROM pg_database WHERE datname = current_database())::text".freeze

      # attnames and atttypes taken in another database (a copy restored
      # here): renumbered by name to this one's columns, before anything is
      # compared with them (the dump keeps the names; a restore numbers the
      # columns anew, its dropped ones left out). Taken here, or before
      # this was recorded (NULL): kept, marked as this database's.
      # A copy's capture functions (vs_capture_N, vs_log_N) are made anew
      # too: they log each column by the source's number (found by the
      # soak: a node joined from a copy logged its writes, and those it
      # received through vs_attnums (dispatch!, rebase_all_columns!), by
      # the source's numbers until a migration's attach; sent on as other
      # columns, a value the wrong type paused every peer). True when rebased.
      def rebase_columns!(conn, table, num)
        names, types, at, here, locals = conn.select_rows("SELECT attnames::text, atttypes::text, atts_db, #{HERE}, local_columns FROM #{SCHEMA}.vs_tables WHERE num = #{num}").first
        return false if at == here
        if at && names
          current = conn.select_rows("SELECT attname, attnum FROM pg_attribute WHERE attrelid = #{conn.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped")
                        .to_h { |n, a| [ n, a.to_s ] }
          names = JSON.parse(names)
          types = types && JSON.parse(types)
          by_num = current.invert
          # by name; a name gone since (renamed after the copy, before this
          # ran): its number, when no recorded name is that column's (a copy
          # keeping its numbers, as a template does; one restored from a dump
          # matches by name)
          rebased = names.filter_map do |attnum, name|
            if current[name] then [ current[name], name, types&.dig(attnum) ]
            elsif by_num[attnum] && !names.value?(by_num[attnum]) then [ attnum, name, types&.dig(attnum) ]
            end
          end
          names = JSON.generate(rebased.to_h { |attnum, name, _| [ attnum, name ] })
          types = types && JSON.generate(rebased.select(&:last).to_h { |attnum, _, type| [ attnum, type ] })
        end
        conn.execute("UPDATE #{SCHEMA}.vs_tables SET attnames = #{names ? "#{conn.quote(names)}::jsonb" : 'NULL'}, " \
                     "atttypes = #{types ? "#{conn.quote(types)}::jsonb" : 'NULL'}, atts_db = #{conn.quote(here)} WHERE num = #{num}")
        return false unless at # (recorded here for the first time: the functions are this database's)
        conn.execute(function_sql(conn, table, num, PG::TextDecoder::Array.new.decode(locals.to_s)))
        true
      end

      # Every table's (join, and migrating: before a migration's change is
      # compared with them); the dispatch functions (vs_attnums: names to
      # numbers for what's applied here) made anew when any was a copy's
      def rebase_all_columns!(conn)
        rebased = conn.select_rows("SELECT name, num FROM #{SCHEMA}.vs_tables WHERE atts_db IS DISTINCT FROM #{HERE} AND to_regclass(name) IS NOT NULL")
                      .map { |table, num| rebase_columns!(conn, table, num.to_i) }
        dispatch!(conn) if rebased.any?
      end

      def follow_renames!(conn, table, num)
        current = conn.select_rows("SELECT attnum, attname FROM pg_attribute WHERE attrelid = #{conn.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped")
                      .to_h { |a, n| [ a.to_s, n ] }
        before = JSON.parse(conn.select_value("SELECT attnames::text FROM #{SCHEMA}.vs_tables WHERE num = #{num}") || 'null')
        renamed = JSON.parse(conn.select_value("SELECT renamed::text FROM #{SCHEMA}.vs_tables WHERE num = #{num}") || '{}')
        moves = before ? before.filter_map { |attnum, old| [ old, current[attnum] ] if current[attnum] && current[attnum] != old } : []
        dropped = before ? before.reject { |attnum, _| current[attnum] }.values : []
        if moves.any? || dropped.any?
          gone = dropped.any? ? "__vs_sync__ - ARRAY[#{dropped.map { |name| conn.quote(name) }.join(', ')}]::text[]" : '__vs_sync__'
          sync = moves.reduce(gone) { |expr, (old, new)| "CASE WHEN #{expr} ? #{conn.quote(old)} THEN (#{expr} - #{conn.quote(old)}) || jsonb_build_object(#{conn.quote(new)}, #{expr}->#{conn.quote(old)}) ELSE #{expr} END" }
          has = (dropped + moves.map(&:first)).map { |old| "__vs_sync__ ? #{conn.quote(old)}" }.join(' OR ')
          # one statement (an implicit transaction, or the caller's): the
          # triggers never left off
          conn.execute(<<~SQL)
            ALTER TABLE #{table} DISABLE TRIGGER USER;
            UPDATE #{table} SET __vs_sync__ = #{sync} WHERE #{has};
            ALTER TABLE #{table} ENABLE TRIGGER USER
          SQL
          moves.each do |old, new|
            renamed.transform_values! { |to| to == old ? new : to } # (renamed twice: the oldest name to the newest)
            renamed[old] = new
          end
        end
        renamed.reject! { |old, new| current.value?(old) || old == new } # (an old name a column has again)
        rekey = "#{SCHEMA}.vs_rekey(#{conn.quote(JSON.generate(renamed))}::jsonb, vals)"
        conn.execute("UPDATE #{SCHEMA}.vs_held SET vals = #{rekey} WHERE tbl = #{conn.quote(table)}") if moves.any? # (waiting, by the old names)
        conn.execute("UPDATE #{SCHEMA}.vs_tables SET attnames = #{conn.quote(JSON.generate(current))}::jsonb, renamed = #{conn.quote(JSON.generate(renamed))}::jsonb WHERE num = #{num}")
      end

      # Columns whose type changed since the last attach (§13), by number. A
      # change logged before it holds the value as it was (text where the
      # column is an integer now): the sender would send it, and a peer
      # migrated too would fail on it every try, for good (found probing type
      # changes). Its value is taken out of the log, so the sender reads it
      # from the row as it does a large value: the row's value as this node's
      # migration made it, when the column was last written by that change,
      # or nothing, when a later write carries its own. (Changes of every
      # origin: this node's, and those relayed.) A change held here, with no
      # row to read, keeps a value the new type takes and loses one it can't.
      def follow_type_changes!(conn, table, num)
        current = conn.select_rows(<<~SQL).to_h { |a, t| [ a.to_s, t ] }
          SELECT attnum, format_type(atttypid, atttypmod) FROM pg_attribute
          WHERE attrelid = #{conn.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped
        SQL
        before = JSON.parse(conn.select_value("SELECT atttypes::text FROM #{SCHEMA}.vs_tables WHERE num = #{num}") || 'null')
        changed = before ? current.select { |attnum, type| before.key?(attnum) && before[attnum] != type }.keys : []
        changed.each do |attnum|
          conn.execute("UPDATE #{SCHEMA}.vs_changes SET vals = vals - #{conn.quote(attnum)} WHERE tbl = #{num} AND vals ? #{conn.quote(attnum)}")
          name = conn.select_value("SELECT attname FROM pg_attribute WHERE attrelid = #{conn.quote(table)}::regclass AND attnum = #{attnum.to_i}")
          conn.execute(<<~SQL)
            DO $$ DECLARE h record; BEGIN
              FOR h IN SELECT hid, vals FROM #{SCHEMA}.vs_held WHERE tbl = #{conn.quote(table)} AND vals ? #{conn.quote(name)} LOOP
                BEGIN
                  PERFORM jsonb_populate_record(NULL::#{table}, jsonb_build_object(#{conn.quote(name)}, h.vals->#{conn.quote(name)}));
                EXCEPTION WHEN data_exception OR datatype_mismatch THEN
                  UPDATE #{SCHEMA}.vs_held SET vals = vals - #{conn.quote(name)} WHERE hid = h.hid;
                END;
              END LOOP;
            END $$
          SQL
        end
        conn.execute("UPDATE #{SCHEMA}.vs_tables SET atttypes = #{conn.quote(JSON.generate(current))}::jsonb WHERE num = #{num}")
      end

      # The table's mark (§13): a comment on its __vs_sync__ column naming its
      # vs_tables number. The gem's own column, so the app never touches it;
      # a comment goes with the table through RENAME and SET SCHEMA, and
      # through pg_dump (a node copied from another keeps it).
      MARK = 'vue_scaffold replication table '

      def mark!(conn, table, num)
        return if mark(conn, table) == num.to_i
        conn.execute("COMMENT ON COLUMN #{table}.__vs_sync__ IS #{conn.quote("#{MARK}#{num.to_i}")}")
      end

      # The vs_tables number a table's mark names (nil: none, or no __vs_sync__ yet)
      def mark(conn, table)
        text = conn.select_value(<<~SQL)
          SELECT col_description(a.attrelid, a.attnum) FROM pg_attribute a
          WHERE a.attrelid = to_regclass(#{conn.quote(table)}) AND a.attname = '__vs_sync__' AND NOT a.attisdropped
        SQL
        text&.start_with?(MARK) ? text.delete_prefix(MARK).to_i : nil
      end

      # Tables renamed since the last attach (§13), found by their marks,
      # before any is registered (by name, a renamed table would be a new
      # one, its log and tombstones left under a number no table has): the
      # one table carrying a number's mark, where that number's name is gone
      # (or is another table now), takes the number under its new name, the
      # old kept for changes and claims still naming it (vs_table_now,
      # vs_retable). Several carrying it (a copy made with LIKE ... INCLUDING
      # ALL, the comment with it) and the named one still there: copies, new
      # tables (their own marks at attach). Several and the named one gone:
      # none taken (which is the table can't be told).
      def follow_table_renames!(conn, tables)
        tables.filter_map { |t| (m = mark(conn, t)) && [ t, m ] }.group_by(&:last).each do |num, carriers|
          old = conn.select_value("SELECT name FROM #{SCHEMA}.vs_tables WHERE num = #{num.to_i}") or next
          names = carriers.map(&:first)
          next if names.include?(old) || names.size > 1
          next if mark(conn, old) == num # (still there, not attached this time: a copy elsewhere)
          rename_table!(conn, num, old, names.first)
        end
      end

      def rename_table!(conn, num, old, new)
        q = ->(s) { conn.quote(s) }
        # a row by the new name already (a table of that name dropped before,
        # its row kept): renamed out of the way, never to resolve
        conn.execute("UPDATE #{SCHEMA}.vs_tables SET name = name || '~' || num WHERE name = #{q[new]} AND num <> #{num.to_i}")
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_tables SET name = #{q[new]}, old_names = array_append(array_remove(old_names, #{q[new]}), #{q[old]}) WHERE num = #{num.to_i};
          UPDATE #{SCHEMA}.vs_held SET tbl = #{q[new]} WHERE tbl = #{q[old]};
          UPDATE #{SCHEMA}.vs_claims SET tbl = #{q[new]} WHERE tbl = #{q[old]};
          UPDATE #{SCHEMA}.vs_staged SET change = jsonb_set(change, '{t}', to_jsonb(#{q[new]}::text)) WHERE change->>'t' = #{q[old]}
        SQL
      end

      # Unique indexes renamed since the last attach (§13; rename_table renames
      # its indexes, rename_index one): found by what they index (expressions,
      # condition, NULL rule), the old name kept for claims still naming it
      # (vs_index_now: a node not migrated yet). Two indexes indexing the
      # same: neither followed.
      def follow_index_renames!(conn, num, ixs)
        sig = ->(ix) { JSON.generate([ ix.exprs, ix.pred, ix.nulls_not_distinct ]) }
        counts = ixs.map(&sig).tally
        current = ixs.select { |ix| counts[sig[ix]] == 1 }.to_h { |ix| [ sig[ix], ix.name ] }
        before = JSON.parse(conn.select_value("SELECT index_sigs::text FROM #{SCHEMA}.vs_tables WHERE num = #{num.to_i}") || 'null') || {}
        renamed = JSON.parse(conn.select_value("SELECT renamed_indexes::text FROM #{SCHEMA}.vs_tables WHERE num = #{num.to_i}") || '{}')
        before.each do |s, old|
          new = current[s]
          next unless new && new != old
          renamed.transform_values! { |to| to == old ? new : to }
          renamed[old] = new
          conn.execute("UPDATE #{SCHEMA}.vs_claims SET idx = #{conn.quote(new)} WHERE idx = #{conn.quote(old)}")
        end
        names = ixs.map(&:name)
        renamed.reject! { |old, new| names.include?(old) || old == new }
        conn.execute("UPDATE #{SCHEMA}.vs_tables SET index_sigs = #{conn.quote(JSON.generate(current))}::jsonb, renamed_indexes = #{conn.quote(JSON.generate(renamed))}::jsonb WHERE num = #{num.to_i}")
      end

      def register(conn, table, local_columns)
        num = conn.select_value("SELECT num FROM #{SCHEMA}.vs_tables WHERE name = #{conn.quote(table)}")
        locals = "ARRAY[#{local_columns.map { |c| conn.quote(c.to_s) }.join(', ')}]::text[]"
        if num
          conn.execute("UPDATE #{SCHEMA}.vs_tables SET local_columns = #{locals} WHERE num = #{num}")
          return num.to_i
        end
        # (past the highest ever given: a dropped table's pruned number never again)
        num = conn.select_value(<<~SQL).to_i
          INSERT INTO #{SCHEMA}.vs_tables (num, name, local_columns)
          VALUES ((SELECT greatest(coalesce(max(num), 0), coalesce((SELECT last_table_num FROM #{SCHEMA}.vs_state), 0)) + 1 FROM #{SCHEMA}.vs_tables),
                  #{conn.quote(table)}, #{locals})
          RETURNING num
        SQL
        conn.execute("UPDATE #{SCHEMA}.vs_state SET last_table_num = greatest(coalesce(last_table_num, 0), #{num})")
        num
      end

      def column_types(conn, table)
        conn.select_rows(<<~SQL).to_h
          SELECT a.attname, format_type(a.atttypid, NULL) FROM pg_attribute a
          WHERE a.attrelid = #{conn.quote(table)}::regclass AND a.attnum > 0 AND NOT a.attisdropped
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

      # The latest version on a row ('~'; rows written before it existed: the
      # newest of its versions).
      # jsonb_build_object over pairs (["key, value", ...]), in calls of at most
      # 50 pairs joined by ||: a function takes at most 100 arguments, and a
      # table may have more than 50 columns (found by the soak test: a table
      # past 50 columns refused every insert)
      def jsonb_object(pairs)
        return "'{}'::jsonb" if pairs.empty?
        pairs.each_slice(50).map { |slice| "jsonb_build_object(#{slice.join(', ')})" }.join(' || ')
      end

      def latest(row) = "coalesce((#{row}.__vs_sync__->>'~')::bigint, #{SCHEMA}.vs_sync_max(#{row}.__vs_sync__), 0)"

      # vs_now() inline (a call per row written saved): the clock, with the
      # floor (vs_state.clock_lead_ms, design §5.2)
      def now_sql = "((floor(extract(epoch FROM #{Schema::CLOCK}) * 1000)::bigint + coalesce((SELECT clock_lead_ms FROM #{SCHEMA}.vs_state), 0) - #{Schema::EPOCH_MS}) << 20)"

      # Two functions per table:
      # - vs_capture_N, BEFORE each row (zz_vs_replicate, after the app's own
      #   BEFORE triggers): stamps the write's version on the row; while
      #   applying a peer's change, makes the row exactly the change (§9.9);
      # - vs_log_N, AFTER each row (_vs_log, before the app's AFTER triggers,
      #   so a row is logged before what its write sets off): writes the
      #   change to the log. AFTER, because only then is it known what really
      #   happened: an upsert's BEFORE INSERT fires even when the row exists
      #   and it becomes an update, or nothing.
      def function_sql(conn, table, num, local_columns)
        cols = columns(conn, table, local_columns)
        fks = parents(conn, table).select { |name, _, _, _| cols.any? { |c, _| c == name } }
        q = ->(name) { conn.quote_column_name(name) }
        types = column_types(conn, table)
        # a value's real size (in an AFTER trigger the row is stored: pg_column_size
        # would be the compressed size); fixed-size types are never large
        size_of = lambda do |name|
          case types[name]
          when 'text', 'bytea', 'character varying', 'character', 'xml', 'citext' then "octet_length(NEW.#{q[name]})"
          when 'json', 'jsonb' then "octet_length(NEW.#{q[name]}::text)"
          when /\[\]\z/ then "pg_column_size(NEW.#{q[name]})"
          end
        end
        is_small = ->(name) { (size = size_of[name]) ? "(NEW.#{q[name]} IS NULL OR #{size} < #{Schema::LARGE})" : 'true' }
        small = ->(name, attnum) { "IF #{is_small[name]} THEN vals := vals || jsonb_build_object('#{attnum}', NEW.#{q[name]}); END IF;" }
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
        all_small = cols.map { |name, _| is_small[name] }.reject { |c| c == 'true' }.join(' AND ')
        all_small = 'true' if all_small.empty?
        build_all = jsonb_object(cols.map { |name, attnum| "'#{attnum}', NEW.#{q[name]}" })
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
        config = conn.select_rows("SELECT groups::text, merge_columns FROM #{SCHEMA}.vs_tables WHERE num = #{num}").first
        groups = JSON.parse(config&.first || '[]')
        merged = PG::TextDecoder::Array.new.decode(config&.last.to_s)
        attnum_of = cols.to_h
        changed = ->(name) { "NEW.#{q[name]} IS DISTINCT FROM OLD.#{q[name]}" }
        both_objects = ->(name) { "jsonb_typeof(NEW.#{q[name]}) = 'object' AND jsonb_typeof(OLD.#{q[name]}) = 'object'" }
        # the keys of a merged column that changed (set, changed or removed)
        keys_changed = ->(name) { "(SELECT key FROM jsonb_object_keys(NEW.#{q[name]}) key UNION SELECT key FROM jsonb_object_keys(OLD.#{q[name]}) key) k WHERE NEW.#{q[name]}->k.key IS DISTINCT FROM OLD.#{q[name]}->k.key" }
        grouped = groups.flatten
        # logging an update: a group whole when any of it changed (§9.2); a
        # merged jsonb column as the keys set and removed (§9.3); others as they are
        on_update = groups.map do |g|
          "IF #{g.map { |n| changed[n] }.join(' OR ')} THEN #{g.map { |n| "cols := cols || #{attnum_of[n]}::int2; #{small[n, attnum_of[n]]}" }.join(' ')} #{g.map { |n| parent[n] }.join(' ')} END IF;"
        end
        on_update += cols.reject { |name, _| grouped.include?(name) }.map do |name, attnum|
          if merged.include?(name)
            "IF #{changed[name]} THEN cols := cols || #{attnum}::int2; " \
              "IF #{both_objects[name]} THEN vals := vals || jsonb_build_object('#{attnum}', jsonb_build_object(" \
              "'$merge', (SELECT coalesce(jsonb_object_agg(k.key, NEW.#{q[name]}->k.key) FILTER (WHERE NEW.#{q[name]} ? k.key), '{}') FROM #{keys_changed[name]}), " \
              "'$del', (SELECT coalesce(jsonb_agg(k.key) FILTER (WHERE NOT NEW.#{q[name]} ? k.key), '[]') FROM #{keys_changed[name]}))); " \
              "ELSE #{small[name, attnum]} END IF; END IF;"
          else
            "IF #{changed[name]} THEN cols := cols || #{attnum}::int2; #{small[name, attnum]} #{parent[name]} END IF;"
          end
        end
        on_update = on_update.join("\n      ")
        # stamping an update: a group's columns together; a merged column's keys
        # each (an object of versions, '*' the version of keys without their own)
        stamp = groups.map do |g|
          "IF #{g.map { |n| changed[n] }.join(' OR ')} THEN s := s || #{jsonb_object(g.map { |n| "#{conn.quote(n)}, v" })}; END IF;"
        end
        stamp += cols.reject { |name, _| grouped.include?(name) }.map do |name, _|
          if merged.include?(name)
            "IF #{changed[name]} THEN IF #{both_objects[name]} THEN " \
              "s := s || jsonb_build_object(#{conn.quote(name)}, (CASE WHEN jsonb_typeof(s->#{conn.quote(name)}) = 'object' THEN s->#{conn.quote(name)} " \
              "ELSE jsonb_build_object('*', #{SCHEMA}.vs_version_of(s->#{conn.quote(name)}, coalesce((s->>'_')::bigint, 0))) END) " \
              "|| (SELECT coalesce(jsonb_object_agg(k.key, v), '{}') FROM #{keys_changed[name]})); " \
              "ELSE s := s || jsonb_build_object(#{conn.quote(name)}, v); END IF; END IF;"
          else
            "IF #{changed[name]} THEN s := s || jsonb_build_object(#{conn.quote(name)}, v); END IF;"
          end
        end
        stamp = stamp.join("\n          ")
        keep_old = cols.map { |name, _| "IF NOT r ? #{conn.quote(name)} THEN NEW.#{q[name]} := OLD.#{q[name]}; END IF;" }.join("\n          ")
        # a side effect of an apply (another table's trigger, a cascade) changes
        # only local columns, and SET NULL foreign keys (each node's cascade)
        set_null = fks.select { |_, _, _, action| %w[n d].include?(action) }.map(&:first)
        all_old = cols.reject { |name, _| set_null.include?(name) }.map { |name, _| "NEW.#{q[name]} := OLD.#{q[name]};" }.join(' ')
        claimed = [ true, 't', 'true' ].include?(conn.select_value("SELECT claimed FROM #{SCHEMA}.vs_tables WHERE num = #{num}"))
        # a unique value set or changed needs a claim granted to this record (§10)
        enforce = !claimed ? '' : <<~PLPGSQL
          IF TG_OP <> 'DELETE' AND current_setting('vs.alone', true) = 'off' AND coalesce(current_setting('vs.unclaimed', true), '') <> 'on' THEN
                nk := #{SCHEMA}.vs_keys(#{num}::smallint, to_jsonb(NEW));
                ok := CASE WHEN TG_OP = 'UPDATE' THEN #{SCHEMA}.vs_keys(#{num}::smallint, to_jsonb(OLD)) ELSE '{}' END;
                FOR ix, kv IN SELECT * FROM jsonb_each(nk) LOOP
                  CONTINUE WHEN ok->ix = kv;
                  IF NOT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_claims c WHERE c.idx = ix AND c.key = kv::text AND c.record_id = NEW.id AND c.node = o) THEN
                    RAISE EXCEPTION 'a unique value not claimed across the cluster: % %', ix, kv USING ERRCODE = 'VS001',
                      DETAIL = jsonb_build_object('table', '#{table}', 'index', ix, 'key', kv)::text;
                  END IF;
                END LOOP;
              END IF;
        PLPGSQL
        <<~SQL
          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_capture_#{num}() RETURNS trigger LANGUAGE plpgsql AS $fn$
          DECLARE
            o smallint; v bigint; tv bigint; s jsonb; r jsonb; nk jsonb; ok jsonb; ix text; kv jsonb;
          BEGIN
            IF current_setting('vs.applying', true) = 'on' THEN
              -- applying a peer's change: the row ends up exactly as the change
              -- says, whatever other triggers did (§9.9)
              IF current_setting('vs.row_tbl', true) IS DISTINCT FROM '#{num}' OR current_setting('vs.row_id', true) IS DISTINCT FROM coalesce(NEW.id, OLD.id)::text THEN
                -- a side effect: the same on every node, so kept local
                IF TG_OP = 'DELETE' THEN
                  -- a row made here, gone because of a change from elsewhere (its parent
                  -- deleted, or it lost a unique value): a conflict, recorded here,
                  -- with the row (the recycle bin, §9.7)
                  IF ((coalesce((OLD.__vs_sync__->>'_')::bigint, 0)) & 1023) = nullif(current_setting('vs.me', true), '')::bigint THEN
                    INSERT INTO #{SCHEMA}.vs_conflicts (kind, tbl, record_id, detail)
                      VALUES (CASE WHEN OLD.id::text = current_setting('vs.side_id', true) THEN 'unique_loser' ELSE 'deleted_with_parent' END,
                              TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME, OLD.id,
                              jsonb_build_object('by_version', current_setting('vs.row_v')::bigint, 'row', to_jsonb(OLD) - '__vs_sync__')
                                || CASE WHEN OLD.id::text = current_setting('vs.side_id', true) THEN coalesce(nullif(current_setting('vs.side_detail', true), '')::jsonb, '{}') ELSE '{}' END);
                  END IF;
                  INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v)
                    VALUES (#{num}, OLD.id, coalesce((OLD.__vs_sync__->>'_')::bigint, 0), greatest(current_setting('vs.row_v')::bigint, #{latest('OLD')}))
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
            #{enforce}
            IF TG_OP = 'DELETE' THEN
              RETURN OLD;                     -- logged after (vs_log)
            ELSIF TG_OP = 'INSERT' THEN
              SELECT t.v INTO tv FROM #{SCHEMA}.vs_tombstones t WHERE t.tbl = #{num} AND t.id = NEW.id;
              v := greatest(#{now_sql}, ((coalesce(tv, 0) >> 10) + 1) << 10) | o;
              -- a row every node inserts alike (a cron slot's job, §14.4): one
              -- version everywhere, so the copies are one row, not lives of it
              IF coalesce(current_setting('vs.version', true), '') <> '' THEN v := current_setting('vs.version')::bigint; END IF;
              NEW.__vs_sync__ := jsonb_build_object('_', v, '~', v);
            ELSE
              s := coalesce(OLD.__vs_sync__, '{}');
              v := greatest(#{now_sql}, ((#{latest('OLD')} >> 10) + 1) << 10) | o;
              #{stamp}
              NEW.__vs_sync__ := s || jsonb_build_object('~', v);
            END IF;
            RETURN NEW;
          END $fn$;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_log_#{num}() RETURNS trigger LANGUAGE plpgsql AS $fn$
          DECLARE
            o smallint; v bigint; b bigint; pb bigint; cols int2[] := '{}'; vals jsonb := '{}';
          BEGIN
            IF current_setting('vs.applying', true) = 'on' THEN RETURN NULL; END IF;
            o := nullif(current_setting('vs.tx_origin', true), '')::smallint;
            IF o IS NULL THEN RETURN NULL; END IF;   -- capture off (a migration), or replication not set up
            IF TG_OP = 'DELETE' THEN
              v := greatest(#{now_sql}, ((#{latest('OLD')} >> 10) + 1) << 10) | o;
              b := coalesce((OLD.__vs_sync__->>'_')::bigint, 0);
              INSERT INTO #{SCHEMA}.vs_changes (origin, xid, n, tbl, id, op, v, b, vals)
                VALUES (o, pg_current_xact_id(), nextval('#{SCHEMA}.vs_n'), #{num}, OLD.id, 'D', v, b, jsonb_build_object('~', #{latest('OLD')}));
              INSERT INTO #{SCHEMA}.vs_tombstones (tbl, id, life, v) VALUES (#{num}, OLD.id, b, v)
                ON CONFLICT (tbl, id) DO UPDATE SET life = greatest(#{SCHEMA}.vs_tombstones.life, EXCLUDED.life), v = greatest(#{SCHEMA}.vs_tombstones.v, EXCLUDED.v);
              RETURN NULL;
            ELSIF TG_OP = 'INSERT' THEN
              v := (NEW.__vs_sync__->>'_')::bigint;
              b := v;
              #{on_insert}
            ELSE
              IF NEW.__vs_sync__ IS NOT DISTINCT FROM OLD.__vs_sync__ THEN RETURN NULL; END IF;   -- nothing stamped: nothing changed
              #{on_update}
              IF cardinality(cols) = 0 THEN RETURN NULL; END IF;
              vals := vals || jsonb_build_object('~', #{latest('OLD')});   -- what the writer had seen (§9.7)
              v := (NEW.__vs_sync__->>'~')::bigint;
              b := coalesce((OLD.__vs_sync__->>'_')::bigint, 0);
            END IF;
            INSERT INTO #{SCHEMA}.vs_changes (origin, xid, n, tbl, id, op, v, b, cols, vals)
              VALUES (o, pg_current_xact_id(), nextval('#{SCHEMA}.vs_n'), #{num}, NEW.id, left(TG_OP, 1), v, b, cols, vals);
            #{claimed ? "DELETE FROM #{SCHEMA}.vs_claims WHERE record_id = NEW.id AND node = o;   -- the row holds its values here now" : ''}
            RETURN NULL;
          END $fn$;
        SQL
      end
    end
  end
end
