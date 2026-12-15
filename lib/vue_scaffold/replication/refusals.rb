# Writes refused for a unique value not claimed across the cluster (VS001,
# §10): an `insert_all`, `upsert_all`, `update_all` or raw SQL setting a
# claimed index's value without a claim. Each is kept here, by table and
# index, with how often, since when, and the app's line that wrote it, so
# the replicator's alerts (§15) say what to change instead of leaving a
# job's error log to tell it: claim first (Claiming.claim!), write under
# `SET LOCAL vs.unclaimed = on`, or declare the index on its model
# (vs_unique_after_the_fact, Declarations) when a duplicate just merges (a
# join table, a sync's cache). In production, this is the last net: the
# tests' WriteCheck finds such writes before they ship.
#
# The refused statement's transaction is aborted, so it's kept on a
# connection of its own to the same database (one per database and
# process). Keeping it never fails the app: a failure is logged, and the
# app's error goes on as it was. Refusals by other programs (psql, scripts)
# aren't seen.
module VueScaffold
  module Replication
    module Refusals
      module_function

      SQLSTATE = 'VS001'
      FRESH = 24 * 60 * 60 # an index refused again after this long: counted anew

      # Listens to Active Record's statements (once per process).
      def subscribe!
        @subscribe ||= Mutex.new
        @subscribe.synchronize do
          return if @subscribed
          @subscribed = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
            refusal = refusal_of(payload[:exception_object])
            record!(payload[:connection], refusal, source) if refusal
          end
        end
      end

      # {table, index, key} of a VS001 error (or one it was raised from), else nil
      def refusal_of(error)
        while error
          if error.is_a?(PG::Error) && error.result&.error_field(PG::Result::PG_DIAG_SQLSTATE) == SQLSTATE
            detail = JSON.parse(error.result.error_field(PG::Result::PG_DIAG_MESSAGE_DETAIL).to_s) rescue {}
            return { table: detail['table'].to_s, index: detail['index'].to_s, key: detail['key'] } if detail['table'] && detail['index']
          end
          error = error.cause
        end
        nil
      end

      # the app's line that made the statement (gems, Rails, this file left out)
      def source
        rails = defined?(Rails) && Rails.respond_to?(:backtrace_cleaner)
        frames = caller
        app = ->(l) { !l.include?('/lib/vue_scaffold/') && !l.include?('/gems/') && !l.include?('/rubies/') && !l.start_with?('<internal') }
        line = (rails ? Rails.backtrace_cleaner.clean(frames) : []).find(&app) || frames.find(&app) # (the cleaner keeps only the app's own files)
        rails && Rails.root ? line&.delete_prefix("#{Rails.root}/") : line
      end

      def record!(ar_connection, refusal, source)
        conninfo = conninfo_of(ar_connection) or return
        lock.synchronize { (@connections[conninfo] ||= Sql.connect(conninfo)).execute(upsert_sql(refusal, source)) }
      rescue StandardError => e
        drop(conninfo) if conninfo
        logger&.warn("vue_scaffold replication: a refused write (#{refusal[:table]} #{refusal[:index]}) not kept: #{e.class}: #{e.message.lines.first&.strip}")
      end

      def upsert_sql(refusal, source)
        q = ->(v) { v.nil? ? 'NULL' : "'#{v.to_s.gsub("'", "''")}'" }
        <<~SQL
          INSERT INTO #{SCHEMA}.vs_refusals AS r (tbl, idx, refusals, first_at, last_at, source, key)
          VALUES (#{q[refusal[:table]]}, #{q[refusal[:index]]}, 1, now(), now(), #{q[source]}, #{q[refusal[:key].to_json]})
          ON CONFLICT (tbl, idx) DO UPDATE SET
            refusals = CASE WHEN r.last_at < now() - interval '#{FRESH} seconds' THEN 1 ELSE r.refusals + 1 END,
            first_at = CASE WHEN r.last_at < now() - interval '#{FRESH} seconds' THEN now() ELSE r.first_at END,
            last_at = now(), source = EXCLUDED.source, key = EXCLUDED.key
        SQL
      end

      # Refusals in the last FRESH seconds: [[table, index, refusals, first_at, last_at, source]]
      def recent(conn)
        conn.select_rows("SELECT tbl, idx, refusals, first_at, last_at, source FROM #{SCHEMA}.vs_refusals WHERE last_at > now() - interval '#{FRESH} seconds' ORDER BY tbl, idx")
      end

      def conninfo_of(ar_connection)
        c = ar_connection&.pool&.db_config&.configuration_hash or return
        { host: c[:host], port: c[:port], dbname: c[:database], user: c[:username], password: c[:password] }
          .compact.map { |k, v| "#{k}='#{v.to_s.gsub(/['\\]/) { |ch| "\\#{ch}" }}'" }.join(' ')
      end

      # one connection per database, one write at a time (a process's threads share them)
      LOCK = Mutex.new
      def lock = LOCK.tap { @connections ||= {} }

      def drop(conninfo)
        lock.synchronize { @connections.delete(conninfo)&.close rescue nil }
      end

      # (tests) closes the connections kept
      def reset!
        lock.synchronize { @connections.each_value { |c| c.close rescue nil }; @connections = {} }
      end

      def logger = (defined?(Rails) && Rails.logger)
    end
  end
end
