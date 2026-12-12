# Unique values across the cluster (§10): every unique index of a replicated
# table (not the primary key), read from the catalog, its key computed by the
# database with the index's own expressions, partial-index condition and NULL
# rules. Generates the functions claims and the apply's duplicate rule use:
#
# - vs_keys(table, row jsonb, all) -> {index: key}: a row's keys (key: a jsonb
#   array of the index's values; none when the row is outside the index); the
#   claimed indexes only, or all of them;
# - vs_key_owner(index, key) -> uuid: the row here holding that key (through
#   the index itself for ordinary column types);
# - vs_key_version(index, versions jsonb) -> bigint: when a row took its key
#   (the newest version of the columns the index reads).
module VueScaffold
  module Replication
    module Uniques
      module_function

      Index = Struct.new(:name, :table, :exprs, :types, :pred, :nulls_not_distinct, :columns, :claimed, keyword_init: true)

      # Types a key value is compared as through the index (a cast from the
      # key's text); others are compared as jsonb (correct, without the index).
      INDEXABLE = /\A(text|character varying|character|citext|uuid|smallint|integer|bigint|numeric|boolean|date|timestamp( with(out)? time zone)?)\z/

      def indexes(conn, table, opt_out: [])
        cols = conn.select_rows("SELECT attname FROM pg_attribute WHERE attrelid = #{conn.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped").flatten
        conn.select_rows(<<~SQL).map do |idx, oid, nkeys, _indkey, pred, nnd|
          SELECT n.nspname || '.' || c.relname, i.indexrelid, i.indnkeyatts, i.indkey::text, pg_get_expr(i.indpred, i.indrelid), i.indnullsnotdistinct
          FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE i.indrelid = #{conn.quote(table)}::regclass AND i.indisunique AND NOT i.indisprimary AND i.indisvalid
          ORDER BY 1
        SQL
          keys = (1..nkeys.to_i).map do |k|
            conn.select_rows(<<~SQL).first
              SELECT pg_get_indexdef(#{oid}, #{k}, true), format_type(a.atttypid, a.atttypmod)
              FROM pg_attribute a WHERE a.attrelid = #{oid} AND a.attnum = #{k}
            SQL
          end
          exprs = keys.map(&:first)
          # the columns it reads: its plain columns, and those named in its expressions and condition
          text = (exprs + [ pred.to_s ]).join(' ')
          used = cols.select { |c| text.match?(/(?<![\w"])"?#{Regexp.escape(c)}"?(?![\w"])/) }
          Index.new(name: idx, table: table, exprs: exprs, types: keys.map(&:last), pred: pred,
                    nulls_not_distinct: [ true, 't', 'true' ].include?(nnd), columns: used, claimed: !opt_out.include?(idx))
        end
      end

      # The functions, one branch per index of every attached table.
      def dispatch_sql(conn, tables)
        all = tables.flat_map { |num, name, opt_out| indexes(conn, name, opt_out: opt_out).map { |ix| [ num, ix ] } }
        q = ->(s) { conn.quote(s) }
        keys_branches = tables.map do |num, name, _|
          ixs = all.select { |n, _| n == num }.map(&:last)
          next if ixs.empty?
          pairs = ixs.map do |ix|
            present = ix.nulls_not_distinct ? 'true' : ix.exprs.map { |e| "(#{e}) IS NOT NULL" }.join(' AND ')
            cond = [ ix.pred && "(#{ix.pred})", present ].compact.join(' AND ')
            "#{q[ix.name]}, CASE WHEN (p_all OR #{ix.claimed}) AND #{cond} THEN jsonb_build_array(#{ix.exprs.map { |e| "to_jsonb(#{e})" }.join(', ')}) END"
          end
          "IF p_tbl = #{num} THEN\n  SELECT jsonb_strip_nulls(jsonb_build_object(#{pairs.join(', ')})) INTO k FROM jsonb_populate_record(NULL::#{name}, r) x;\nEND IF;"
        end.compact
        owner_branches = all.map do |_, ix|
          conds = ix.exprs.each_with_index.map do |e, i|
            value = if ix.types[i].match?(INDEXABLE) then "(p_key->>#{i})::#{ix.types[i]}"
                    elsif ix.types[i].start_with?('json') then "(p_key->#{i})::#{ix.types[i]}"
                    end
            if value
              ix.nulls_not_distinct ? "(#{e}) IS NOT DISTINCT FROM #{value}" : "(#{e}) = #{value}"
            else
              "to_jsonb(#{e}) = p_key->#{i}"
            end
          end
          conds << "(#{ix.pred})" if ix.pred
          "IF p_idx = #{q[ix.name]} THEN\n  SELECT id INTO o FROM #{ix.table} WHERE #{conds.join(' AND ')} LIMIT 1;\n  RETURN o;\nEND IF;"
        end
        version_branches = all.map do |_, ix|
          parts = ix.columns.map { |c| "#{SCHEMA}.vs_version_of(s->#{q[c]}, 0)" } + [ "(s->>'_')::bigint" ]
          "IF p_idx = #{q[ix.name]} THEN RETURN greatest(#{parts.join(', ')}); END IF;"
        end
        <<~SQL
          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_keys(p_tbl smallint, r jsonb, p_all boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql STABLE AS $fn$
          DECLARE k jsonb;
          BEGIN
            #{keys_branches.join("\n")}
            RETURN coalesce(k, '{}');
          END $fn$;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_key_owner(p_idx text, p_key jsonb) RETURNS uuid LANGUAGE plpgsql STABLE AS $fn$
          DECLARE o uuid;
          BEGIN
            #{owner_branches.join("\n")}
            RETURN NULL;
          END $fn$;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_key_version(p_idx text, s jsonb) RETURNS bigint LANGUAGE plpgsql IMMUTABLE AS $fn$
          BEGIN
            #{version_branches.join("\n")}
            RETURN (s->>'_')::bigint;
          END $fn$;
        SQL
      end
    end
  end
end
