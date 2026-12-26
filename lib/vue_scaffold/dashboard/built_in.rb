# Ready-made dashboard widgets over the gem's own data, each one line in the
# app's config.dashboard (site admins only unless given admin: false; a title
# of the app's own as the first argument; any widget option):
#
#   d.replication                 # this node, the setup (one node, or the peers and how far behind), open alerts
#   d.alerts                      # the app's own alerts on (config.alerts), the most serious first
#   d.failed_jobs                 # replicated jobs that failed (kept with the log), with their errors
#   d.failed_jobs extra: ->(user) { [ [ time, 'MyJob', 'dead', 'error' ], ... ] }  # the app's own queue's too (unresolved: dead, failing)
#   d.sign_ins                    # signed in today, sessions, locked out, wrong passwords pending, disabled
#   d.database                    # the database's size, its largest tables (tables: 10), the rest in a "+N more" line
#   d.top_queries                 # the queries taking the database's time (pg_stat_statements; queries: 10)
#
# Labels from the locale (dashboard.*), English by default.
class VueScaffold::Dashboard
  module BuiltIn
    def replication(title = nil, **options)
      values(title || BuiltIn.t(:replication, 'Replication'), **{ admin: true, refresh: 60, id: 'replication' }.merge(options)) { |_user| BuiltIn.replication_data }
    end

    # The app's own alerts on (Maintenance > Alerts; not replication's, which
    # d.replication counts): level, node, message, since. limit: how many.
    def alerts(title = nil, limit: 10, **options)
      columns = [ BuiltIn.t(:level, 'Level'), BuiltIn.t(:alert, 'Alert'), BuiltIn.t(:since, 'Since') ]
      table(title || BuiltIn.t(:alerts, 'Alerts'), columns: columns, **{ admin: true, refresh: 60, id: 'alerts', empty: BuiltIn.t(:no_alerts, 'No alerts on') }.merge(options)) do |_user|
        BuiltIn.alerts_data(limit)
      end
    end

    # extra: rows of the app's own failed jobs, [ time, job, state, error ]
    # each, merged in by time (newest first); limit: how many shown
    def failed_jobs(title = nil, extra: nil, limit: 10, **options)
      columns = [ BuiltIn.t(:when, 'When'), BuiltIn.t(:job, 'Job'), BuiltIn.t(:state, 'State'), BuiltIn.t(:error, 'Error') ]
      table(title || BuiltIn.t(:failed_jobs, 'Failed jobs'), columns: columns, **{ admin: true, refresh: 120, id: 'failed_jobs', empty: BuiltIn.t(:no_unresolved_failed_jobs, 'No failed jobs') }.merge(options)) do |user|
        BuiltIn.failed_jobs_data(user, extra: extra, limit: limit)
      end
    end

    def sign_ins(title = nil, **options)
      values(title || BuiltIn.t(:sign_ins, 'Sign-ins'), **{ admin: true, refresh: 300, id: 'sign_ins' }.merge(options)) { |_user| BuiltIn.sign_ins_data }
    end

    # tables: how many of the largest shown
    # limit: how many tables shown, the largest first (the rest in one "+N
    # more tables" line); none (nil, 0 or :none): every one. (tables: its
    # older name.) Sizes right-aligned.
    def database(title = nil, limit: 25, tables: nil, **options)
      limit = tables unless tables.nil?
      limit = nil if limit.to_s == 'none' || limit.to_i <= 0
      columns = [ BuiltIn.t(:table, 'Table'), size = BuiltIn.t(:size, 'Size') ]
      table(title || BuiltIn.t(:database, 'Database'), columns: columns, **{ admin: true, refresh: 600, id: 'database', align: { size => :right } }.merge(options)) { |_user| BuiltIn.database_data(limit) }
    end

    # queries: how many shown. PostgreSQL's pg_stat_statements: the library
    # preloaded (shared_preload_libraries) and the extension created in the
    # app's database; else the widget says what's missing
    def top_queries(title = nil, queries: 10, **options)
      columns = [ BuiltIn.t(:calls, 'Calls'), BuiltIn.t(:total_time, 'Total'), BuiltIn.t(:mean_time, 'Mean'), BuiltIn.t(:rows, 'Rows'), BuiltIn.t(:query, 'Query') ]
      table(title || BuiltIn.t(:top_queries, 'Top queries'), columns: columns, **{ admin: true, refresh: 300, id: 'top_queries' }.merge(options)) { |_user| BuiltIn.top_queries_data(queries) }
    end

    class << self
      def t(key, default) = I18n.t("dashboard.#{key}", default: default)

      # 850 ms, 12.3 s, 4.2 min, 1.5 h (a no-break space: never on two lines)
      def duration(ms)
        ms = ms.to_f
        return "#{ms < 10 ? ms.round(1) : ms.round}\u00a0ms" if ms < 1000
        return "#{(ms / 1000).round(1)}\u00a0s" if ms < 60_000
        return "#{(ms / 60_000).round(1)}\u00a0min" if ms < 3_600_000
        "#{(ms / 3_600_000).round(1)}\u00a0h"
      end

      # A statement's text with its quoted values hidden: pg_stat_statements
      # stores values as $1, $2..., but some commands (NOTIFY's payload, a
      # command typed by hand) keep theirs. Strings ('...', E'...', $tag$...$tag$)
      # become '…' (one cut short: to its end); comments and "identifiers" kept.
      QUOTED = /(?<kept>--[^\n]*|\/\*.*?\*\/|"(?:[^"]|"")*")|[Ee]'(?:[^'\\]|''|\\.)*(?:'|\z)|(?:[BbXx]|[Uu]&)?'(?:[^']|'')*(?:'|\z)|\$(?<tag>[A-Za-z_]\w*)?\$.*?(?:\$\k<tag>\$|\z)/m

      def masked(query)
        query.to_s.gsub(QUOTED) { $~[:kept] || "'…'" }
      end

      # this database's statements by their total time, the first row all of
      # them together and since when they're counted (pg_stat_statements_reset)
      def top_queries_data(limit)
        conn = ActiveRecord::Base.connection
        unless conn.select_value("SELECT 1 FROM pg_extension WHERE extname = 'pg_stat_statements'")
          loaded = conn.select_value('SHOW shared_preload_libraries').to_s.split(',').map(&:strip).include?('pg_stat_statements')
          return [ [ '', '', '', '', loaded ? t(:statements_no_extension, 'pg_stat_statements is loaded but not created in this database: CREATE EXTENSION pg_stat_statements') :
                                              t(:statements_not_loaded, "pg_stat_statements isn't loaded: shared_preload_libraries = 'pg_stat_statements' in PostgreSQL's settings, a restart, then CREATE EXTENSION pg_stat_statements") ] ]
        end
        mine = 'dbid = (SELECT oid FROM pg_database WHERE datname = current_database())'
        calls, total, rows = conn.select_rows("SELECT COALESCE(sum(calls), 0), COALESCE(sum(total_exec_time), 0), COALESCE(sum(rows), 0) FROM pg_stat_statements WHERE #{mine}").first
        since = conn.select_value('SELECT stats_reset FROM pg_stat_statements_info') rescue nil
        top = conn.select_rows(<<~SQL)
          SELECT calls, total_exec_time, mean_exec_time, rows, query FROM pg_stat_statements
          WHERE #{mine} AND query !~* '^\\s*(NOTIFY|LISTEN|UNLISTEN)\\M' ORDER BY total_exec_time DESC LIMIT #{limit.to_i}
        SQL
        [ [ calls.to_i, duration(total), '', rows.to_i, t(:statements_all, 'all, since %{since}') % { since: ago(since && Time.zone.parse(since.to_s)) } ] ] +
          top.map { |c, tot, mean, r, query| [ c.to_i, duration(tot), duration(mean), r.to_i, masked(query).gsub(/\s+/, ' ').strip.truncate(300) ] }
      end

      # "12 min ago", "3 h ago", "2 days ago"
      def ago(time)
        return t(:never, 'never') unless time
        seconds = (Time.current - time).to_i
        return t(:just_now, 'just now') if seconds < 60
        return t(:minutes_ago, '%{count} min ago') % { count: seconds / 60 } if seconds < 2 * 3600
        return t(:hours_ago, '%{count} h ago') % { count: seconds / 3600 } if seconds < 2 * 86_400
        t(:days_ago, '%{count} days ago') % { count: seconds / 86_400 }
      end

      def replication_data
        conn = ActiveRecord::Base.connection
        me = VueScaffold::Replication.enabled? && VueScaffold::Replication::Node.state(conn)
        return { t(:replication, 'Replication') => t(:replication_off, 'off (no replication.yml)') } unless me
        schema = VueScaffold::SCHEMA
        origin = me[:origin].to_i
        peers = VueScaffold::Replication::Node.peers(conn)
        status = VueScaffold::Replication::Status.peers(conn)
        values = { t(:this_node, 'This node') => "#{me[:node]} (#{me[:state]})",
                   t(:setup, 'Setup') => peers.empty? ? t(:single_node, 'a single node: no peers, nothing replicated between nodes') : t(:nodes, '%{count} nodes') % { count: peers.size + 1 } }
        head = conn.select_value("SELECT max(seq) FROM #{schema}.vs_transactions WHERE origin = #{origin}").to_i
        peers.each do |peer_origin, node, _|
          peer = status[peer_origin] || {}
          values[node] =
            if peer[:error_since]
              t(:not_answering, 'not answering since %{since}: %{error}') % { since: ago(peer[:error_since]), error: peer[:error].to_s.truncate(80) }
            else
              acked = conn.select_value("SELECT seq FROM #{schema}.vs_peer_positions WHERE peer = #{peer_origin.to_i} AND origin = #{origin}").to_i
              behind = conn.select_value("SELECT count(*) FROM #{schema}.vs_transactions WHERE origin = #{origin} AND seq > #{acked} AND seq <= #{head}").to_i
              behind.zero? ? t(:up_to_date, 'up to date') : t(:behind, "%{count} of this node's transaction(s) not yet there") % { count: behind }
            end
        end
        open = conn.select_rows("SELECT message FROM #{schema}.vs_alerts WHERE cleared_at IS NULL ORDER BY since").flatten
        values[t(:open_alerts, 'Open alerts')] = open.empty? ? t(:none, 'none') : "#{open.size}: #{open.first.truncate(120)}"
        values
      end

      def alerts_data(limit)
        return [] unless VueScaffold.config.alerts.configured?
        VueScaffold::Alert.unscoped.open.reorder(Arel.sql("#{VueScaffold::Models::Alert::LEVEL_SQL} DESC"), :opened_at).limit(limit.to_i).map do |alert|
          level = I18n.t("alerts.levels.#{alert.level}", default: alert.level)
          level = "#{level} (#{I18n.t('alerts.states.acknowledged')})" if alert.acknowledged_at
          [ level, [ alert.node, alert.message.to_s.truncate(160) ].compact.join(': '), ago(alert.opened_at) ]
        end
      end

      def failed_jobs_data(user, extra:, limit:)
        rows = VueScaffold::Replication.enabled? ? ActiveRecord::Base.connection.select_rows(<<~SQL) : []
          SELECT finished_at, job_class, error FROM #{VueScaffold::SCHEMA}.vs_jobs
          WHERE state = 'failed' ORDER BY finished_at DESC LIMIT #{limit.to_i}
        SQL
        jobs = rows.map { |at, job, error| [ Time.zone.parse(at.to_s), job, t(:replicated_failed, 'replicated, failed'), error.to_s.gsub(/\s+/, ' ').strip.sub(/\A\|+/, '') ] }
        jobs += Array(extra&.call(user))
        jobs.sort_by { |at, *| -at.to_i }.first(limit).map { |at, job, state, error| [ ago(at), job, state, error.to_s.truncate(160) ] }
      end

      def sign_ins_data
        users = VueScaffold::User.unscoped
        { t(:signed_in, 'Signed in (24 h)') => users.where("(timestamps->>'login')::bigint > ?", 1.day.ago.to_i).count,
          t(:sessions, 'Sessions active (24 h)') => VueScaffold::Session.unscoped.where('updated_at > ?', 1.day.ago).count,
          t(:locked, 'Locked out now') => users.where("(timestamps->>'locked')::bigint > ?", Time.now.to_i - VueScaffold::Security.lockout_expiry.to_i).count,
          t(:wrong_passwords, 'Wrong passwords pending') => users.where("(counters->>'password_attempts')::int > 0").count, # (since each one's last good sign-in)
          t(:disabled_users, 'Disabled users') => users.where(enabled: false).count } # (accounts switched off, not sign-ins)
      end

      # the total first, then the largest tables (a partitioned one: its
      # partitions together), every schema but PostgreSQL's own; the rest in
      # one line ("+80 more tables", their size together)
      def database_data(limit)
        conn = ActiveRecord::Base.connection
        sized = conn.select_rows(<<~SQL).map { |name, bytes| [ name, bytes.to_i ] }
          SELECT n.nspname || '.' || c.relname,
                 COALESCE((SELECT sum(pg_total_relation_size(i.inhrelid)) FROM pg_inherits i WHERE i.inhparent = c.oid), 0) + pg_total_relation_size(c.oid) AS bytes
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'
          ORDER BY bytes DESC, 1
        SQL
        pretty = ->(bytes) { conn.select_value("SELECT pg_size_pretty(#{bytes.to_i}::bigint)") }
        shown, rest = limit ? [ sized.first(limit), sized.drop(limit) ] : [ sized, [] ] # (no limit: every table)
        rows = [ [ t(:total, 'Total'), conn.select_value('SELECT pg_size_pretty(pg_database_size(current_database()))') ] ]
        rows += shown.map { |name, bytes| [ name, pretty.(bytes) ] }
        rows << [ t(:more_tables, '+%{count} more tables') % { count: rest.size }, pretty.(rest.sum(&:last)) ] if rest.any?
        rows
      end
    end
  end

  include BuiltIn
end
