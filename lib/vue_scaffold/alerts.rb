# The app's own alerts (docs/design/app-alerts.md), apart from
# replication's (Replication::Alerts: always recorded, emailed as
# replication.yml says). Optional: off until the app declares a check, a
# kind or recipients (config.alerts).
#
#   VueScaffold.configure do |config|
#     config.alerts.to = -> { %w[ops@example.org] }   # default: the site_email setting
#     config.alerts.kind :disk, level: :critical, scope: :node, delay: 5.minutes, repeat: 4.hours
#     config.alerts.check(:disk, every: 5.minutes, scope: :node) { |now| Disk.full(now) } # { 'disk:/var' => '95% full' }
#   end
#   VueScaffold::Alert.raise!('import_failed:42', 'Import of x.csv failed: ...', record: import)
#   VueScaffold::Alert.clear!('import_failed:42')
#
# A key is "kind" or "kind:detail"; its kind is what's before the first
# colon. Each alert is one row of admin.alerts, its id a UUIDv5 of its node
# (a node kind's) and key: the same row whichever node writes it. A round
# (round!: the replicator's poll with replication, AlertsJob without) runs
# the checks that are due, the cluster's on one node only (cluster_here?),
# and clears expired events.
module VueScaffold
  module Alerts
    LEVELS = %w[info warning critical].freeze
    SCOPES = %w[cluster node].freeze
    KIND_OPTIONS = %i[level scope delay repeat expire to].freeze
    DEFAULTS = { level: 'warning', scope: 'cluster', delay: 30 * 60, repeat: 24 * 60 * 60, expire: nil, to: nil }.freeze
    # the gem's own kind: a check that raised or ran too long (each node's own)
    CHECK_FAILED = 'alerts_check_failed'
    CHECK_SLOW = 60          # seconds: a check longer than this is reported
    KEEP = 90 * 24 * 60 * 60 # cleared this long ago: deleted with their events
    PRUNE_EVERY = 24 * 60 * 60
    NO_PRIMARY = 2 * 60      # not exclusive this long: every node runs the cluster's checks
    PRUNE = '__prune__'      # (alert_checks: when history was last pruned here)

    Kind = Struct.new(:name, :level, :scope, :delay, :repeat, :expire, :to, keyword_init: true) do
      def node? = scope == 'node'
    end

    Check = Struct.new(:name, :every, :scope, :block, keyword_init: true) do
      def node? = scope == 'node'
    end

    # config.alerts
    class Settings
      attr_reader :kinds, :checks
      # recipients: a callable (no argument) returning addresses; nil: the
      # site_email setting; returning none: the page only
      attr_reader :to

      def initialize
        @kinds = {}
        @checks = {}
        @to = nil
      end

      def to=(value)
        raise ArgumentError, 'config.alerts.to: a callable returning addresses (-> { %w[ops@example.org] })' unless value.nil? || value.respond_to?(:call)
        @to = value
      end

      def kind(name, **options)
        unknown = options.keys - KIND_OPTIONS
        raise ArgumentError, "config.alerts.kind #{name}: #{unknown.join(', ')} unknown (#{KIND_OPTIONS.join(', ')})" if unknown.any?
        name = name.to_s
        raise ArgumentError, "config.alerts.kind: #{name.inspect} is no kind (a word, no colon)" if name.empty? || name.include?(':')
        raise ArgumentError, "config.alerts.kind #{name}: the gem's own" if name == CHECK_FAILED
        settings = DEFAULTS.merge(options.compact)
        settings[:level] = settings[:level].to_s
        settings[:scope] = settings[:scope].to_s
        raise ArgumentError, "config.alerts.kind #{name}: level #{LEVELS.join(', ')}, not #{settings[:level].inspect}" unless LEVELS.include?(settings[:level])
        raise ArgumentError, "config.alerts.kind #{name}: scope #{SCOPES.join(' or ')}, not #{settings[:scope].inspect}" unless SCOPES.include?(settings[:scope])
        %i[delay repeat expire].each do |option|
          next if settings[option].nil? && option == :expire
          raise ArgumentError, "config.alerts.kind #{name}: #{option} in seconds (5.minutes), not #{settings[option].inspect}" unless settings[option].respond_to?(:to_i) && settings[option].to_i >= 0
          settings[option] = settings[option].to_i
        end
        raise ArgumentError, "config.alerts.kind #{name}: to: a callable (-> { [...] } or ->(alert) { [...] })" unless settings[:to].nil? || settings[:to].respond_to?(:call)
        @kinds[name] = Kind.new(name: name, **settings)
      end

      def check(name, every:, scope: :cluster, &block)
        name = name.to_s
        raise ArgumentError, "config.alerts.check #{name}: a block returning { key => message }" unless block
        raise ArgumentError, "config.alerts.check #{name}: scope #{SCOPES.join(' or ')}, not #{scope.inspect}" unless SCOPES.include?(scope.to_s)
        raise ArgumentError, "config.alerts.check #{name}: every: in seconds, at least 30 (30.seconds), not #{every.inspect}" unless every.respond_to?(:to_i) && every.to_i >= 30
        raise ArgumentError, "config.alerts.check: #{name.inspect} is a name the gem keeps" if name.empty? || name == PRUNE
        @checks[name] = Check.new(name: name, every: every.to_i, scope: scope.to_s, block: block)
      end

      # on: something declared
      def configured? = kinds.any? || checks.any? || !to.nil?

      # the kind's settings (undeclared: the defaults; the gem's own: each node's)
      def kind_for(name)
        name = name.to_s
        return @kinds[name] if @kinds.key?(name)
        return Kind.new(name: name, **DEFAULTS.merge(scope: 'node')) if name == CHECK_FAILED
        Kind.new(name: name, **DEFAULTS)
      end

      # (tests)
      def reset!
        initialize
      end
    end

    # GET /_vs/alerts/health: for an outside monitor, as replication's health
    # is. 200 with no critical alert on, else 503; the body counts the alerts
    # on by level, nothing more (no messages, keys or nodes: anyone who can
    # reach it may ask). App alerts off: not here (the app answers, a 404).
    class Health
      PATH = '/_vs/alerts/health'.freeze

      def initialize(app)
        @app = app
      end

      def call(env)
        return @app.call(env) unless env['PATH_INFO'] == PATH && env['REQUEST_METHOD'] == 'GET' && VueScaffold.config.alerts.configured?
        answer
      end

      # (its own rescue: the app's errors, every other request's, are the app's)
      def answer
        counts = ActiveRecord::Base.connection_pool.with_connection { VueScaffold::Alert.unscoped.open.group(:level).count }
        open = LEVELS.to_h { |level| [ level, counts[level].to_i ] }
        status = open['critical'].positive? ? 'critical' : 'ok'
        [ status == 'ok' ? 200 : 503, { 'content-type' => 'application/json', 'cache-control' => 'no-store' }, [ JSON.generate(status: status, open: open) ] ]
      rescue StandardError => e
        [ 503, { 'content-type' => 'application/json' }, [ JSON.generate(status: 'error', error: e.class.name) ] ]
      end
    end

    module_function

    def settings = VueScaffold.config.alerts
    def kind_of(key) = key.to_s.split(':', 2).first

    # This node's name (replication.yml's node), nil without replication.
    def node = VueScaffold::Replication.settings&.node

    # The row's id: the same on every node for the same alert.
    def id_for(key, node: nil)
      kind = settings.kind_for(kind_of(key))
      at = kind.node? ? (node || self.node).to_s : ''
      Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_alert:#{at}/#{key}")
    end

    # Opens the alert, or updates the one on (its message, level, details,
    # record), or reopens it. Never raises (logged): the app's work goes on.
    # In a connection of its own, so it holds when the caller's transaction
    # rolls back (what rolled it back is usually what's reported).
    def raise!(key, message, level: nil, details: nil, record: nil, check: nil, now: Time.now)
      key = key.to_s
      raise ArgumentError, "an alert's key: kind or kind:detail, not #{key.inspect}" if kind_of(key).blank?
      separately { write(key, message, level: level, details: details, record: record, check: check, now: now) }
    rescue StandardError => e
      log("raise! #{key}: #{e.class}: #{e.message}")
      nil
    end

    # Clears the alert (none on: nothing). Never raises.
    def clear!(key, event: 'cleared', user: nil, now: Time.now)
      separately { clear_row(id_for(key), event: event, user: user, now: now) }
    rescue StandardError => e
      log("clear! #{key}: #{e.class}: #{e.message}")
      false
    end

    # One round: the checks that are due (a node's on every node, the
    # cluster's where cluster_here?), events expired, history pruned daily.
    # Nothing while app alerts aren't configured. Each round alone per node
    # (an advisory lock: an AlertsJob still running is left to finish).
    def round!(now: Time.now)
      return false unless settings.configured?
      conn = ActiveRecord::Base.connection
      return false unless table?(conn)
      lock = Zlib.crc32("vue_scaffold:alerts:#{node}") & 0x7fffffff
      return false unless conn.select_value("SELECT pg_try_advisory_lock(#{lock})")
      begin
        cluster = cluster_here?(conn)
        last = conn.select_rows("SELECT name, ran_at FROM #{SCHEMA}.alert_checks").to_h { |name, at| [ name, at.is_a?(Time) ? at : Time.parse(at.to_s) ] }
        settings.checks.each_value do |check|
          next unless check.node? || cluster
          next if last[check.name] && now - last[check.name] < check.every
          run_check(conn, check, now)
        end
        expire!(conn, now, cluster)
        notify!(conn, now, cluster)
        prune!(conn, now) if cluster && (last[PRUNE].nil? || now - last[PRUNE] >= PRUNE_EVERY)
        true
      ensure
        conn.select_value("SELECT pg_advisory_unlock(#{lock})")
      end
    end

    # The replicator's call: a round whose failure is logged, never raised
    # (replication's own work goes on)
    def round_safely!(logger = nil)
      round!
    rescue StandardError => e
      (logger || Rails.logger)&.error("[vs-alerts] round failed: #{e.class}: #{e.message}")
      false
    end

    # Runs the cluster's checks here? Replication off, a single node, or the
    # primary (exclusive, its own vote): yes. Not exclusive for NO_PRIMARY (a
    # split, a tie): every node does (two emails in a split beat none).
    def cluster_here?(conn = ActiveRecord::Base.connection)
      return true unless VueScaffold::Replication.enabled?
      state = VueScaffold::Replication::Primary.local_state(conn, VueScaffold::Replication::Primary.settings) or return true
      return true if state[:alone]
      return state[:vote] == state[:me] if state[:exclusive]
      routing = VueScaffold::Replication::Routing.state(conn) or return true
      since = routing[:not_exclusive_since] || routing[:routed_at]
      since.nil? || Time.now - since >= NO_PRIMARY
    end

    # -- the round's parts

    def run_check(conn, check, now)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = nil
      begin
        found = normalize(check.block.call(now))
      rescue StandardError => e
        error = "#{e.class}: #{e.message.to_s.truncate(300)}"
      end
      took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      failed = "#{CHECK_FAILED}:#{check.name}"
      if error
        # its keys stay as they were: a broken check clears nothing
        write(failed, "The alert check #{check.name} failed: #{error}#{where(check)}", now: now)
      else
        skipped = found.keys.reject { |key| settings.kind_for(kind_of(key)).scope == check.scope }
        found.except!(*skipped)
        here = check.node? ? node : nil
        found.each { |key, values| write(key, values[:message], **values.except(:message), check: check.name, now: now) }
        stale = conn.select_rows(<<~SQL)
          SELECT id, key FROM #{SCHEMA}.alerts
          WHERE check_name = #{conn.quote(check.name)} AND cleared_at IS NULL AND node IS NOT DISTINCT FROM #{conn.quote(here)}
        SQL
        stale.each { |id, key| clear_row(id, now: now) unless found.key?(key) }
        problems = []
        problems << "returned #{skipped.join(', ')} of a #{check.node? ? 'cluster' : 'node'} kind (a #{check.scope} check: skipped)" if skipped.any?
        problems << "took #{took.round} s (over #{CHECK_SLOW} s)" if took > CHECK_SLOW
        if problems.any?
          write(failed, "The alert check #{check.name} #{problems.join('; ')}#{where(check)}", now: now)
        else
          clear_row(id_for(failed), now: now)
        end
      end
      ran(conn, check.name, now, took: took, error: error)
    end

    def where(check)
      location = check.block.source_location
      location ? " (#{location.join(':')})" : ''
    end

    # { key => { message:, level:, details:, record: } }
    def normalize(result)
      raise ArgumentError, "returned #{result.class}, not { key => message }" unless result.nil? || result.is_a?(Hash)
      (result || {}).to_h do |key, value|
        values = value.is_a?(Hash) ? value.symbolize_keys.slice(:message, :level, :details, :record) : { message: value }
        raise ArgumentError, "#{key}: no message" if values[:message].blank?
        raise ArgumentError, "#{key.inspect} is no key (kind or kind:detail)" if kind_of(key).blank?
        [ key.to_s, values ]
      end
    end

    # Event alerts of a kind with expire, not raised for that long: cleared
    # (the cluster's on the node that runs the cluster's checks, a node's by
    # its node)
    def expire!(conn, now, cluster)
      settings.kinds.each_value do |kind|
        next unless kind.expire && (kind.node? || cluster)
        rows = conn.select_values(<<~SQL)
          SELECT id FROM #{SCHEMA}.alerts
          WHERE kind = #{conn.quote(kind.name)} AND check_name IS NULL AND cleared_at IS NULL
            AND raised_at < #{conn.quote((now - kind.expire).utc.iso8601(6))}
            AND node IS NOT DISTINCT FROM #{conn.quote(kind.node? ? node : nil)}
        SQL
        rows.each { |id| clear_row(id, event: 'expired', now: now) }
      end
    end

    # -- emails

    # Emails what's due here (the cluster's alerts where cluster_here?, a
    # node's by its node): on for its kind's delay and not yet emailed;
    # still on, emailed `repeat` ago and not acknowledged; cleared after
    # being emailed. One email per recipient with every alert due for them.
    # An alert with no recipients is shown on the page only.
    def notify!(conn, now, cluster)
      due = []
      VueScaffold::Alert.unscoped.where.not(level: 'info').where('cleared_at IS NULL OR notified_at IS NOT NULL').find_each do |alert|
        kind = settings.kind_for(alert.kind)
        next unless alert.node.nil? ? (!kind.node? && cluster) : alert.node == node
        what =
          if alert.cleared_at then :cleared
          elsif alert.notified_at.nil? then (:opened if now - alert.opened_at >= kind.delay)
          elsif alert.acknowledged_at.nil? && kind.repeat.positive? && now - alert.notified_at >= kind.repeat then :repeated
          end
        due << [ alert, what, kind ] if what
      end
      return 0 if due.empty?
      by_recipient = Hash.new { |h, k| h[k] = [] }
      sent = []
      due.each do |alert, what, kind|
        emails = recipients(alert, kind)
        emails.each { |email| by_recipient[email] << item(alert, what) }
        sent << [ alert, what ] if emails.any? || what == :cleared
      end
      by_recipient.each { |email, items| VueScaffold::AlertMailer.alert_notice(email, items, node).deliver_later }
      at = conn.quote(now.utc.iso8601(6))
      sent.each do |alert, what|
        if what == :cleared
          conn.execute("UPDATE #{SCHEMA}.alerts SET notified_at = NULL WHERE id = #{conn.quote(alert.id)}") # (its end told, or no one to tell)
          next if by_recipient.empty?
          event(conn, alert.id, 'emailed', "cleared: #{alert.message}", now)
        else
          conn.execute("UPDATE #{SCHEMA}.alerts SET notified_at = #{at} WHERE id = #{conn.quote(alert.id)}")
          event(conn, alert.id, what == :opened ? 'emailed' : 'repeated', alert.message, now)
        end
      end
      by_recipient.size
    end

    # The alert's recipients: its kind's `to` (given the alert, or not), else
    # config.alerts.to, else the site_email setting. Blanks and duplicates
    # dropped; one that fails: logged, the defaults' instead.
    def recipients(alert, kind = settings.kind_for(alert.kind))
      callable = kind.to || settings.to
      list =
        if callable
          begin
            callable.arity.zero? ? callable.call : callable.call(alert)
          rescue StandardError => e
            log("recipients of #{alert.key}: #{e.class}: #{e.message}")
            VueScaffold.site_admin_email
          end
        else
          VueScaffold.site_admin_email
        end
      Array(list).flatten.map { |email| email.to_s.strip }.reject(&:empty?).uniq
    end

    # what the email says of one alert
    def item(alert, what)
      { 'what' => what.to_s, 'level' => alert.level, 'node' => alert.node, 'message' => alert.message,
        'since' => alert.opened_at.utc.iso8601, 'cleared' => alert.cleared_at&.utc&.iso8601,
        'url' => page_url(alert), 'record_url' => record_url(alert) }
    end

    # the alert's page (Maintenance > Alerts), once it has one
    def page_url(alert)
      return nil unless VueScaffold::Alert.respond_to?(:vs_member_path)
      url(VueScaffold::Alert.vs_member_path(id: alert.id, locale: I18n.default_locale))
    rescue StandardError
      nil
    end

    # the record's page, when its model has one
    def record_url(alert)
      model = alert.record_type.to_s.safe_constantize
      return nil unless model.respond_to?(:vs_member_path) && alert.record_id.present?
      url(model.vs_member_path(id: alert.record_id, locale: I18n.default_locale))
    rescue StandardError
      nil
    end

    def url(path)
      options = Rails.application.config.action_mailer.default_url_options || {}
      host = options[:host].presence || VueScaffold::Configuration['site_host'].to_s.strip.presence or return nil
      "#{options[:protocol] || 'https'}://#{host}#{":#{options[:port]}" if options[:port]}#{path}"
    end

    # Alerts cleared KEEP ago, their history with them; history whose alert
    # is gone (another way) once as old
    def prune!(conn, now)
      before = conn.quote((now - KEEP).utc.iso8601(6))
      VueScaffold::Replication.splittable do
        conn.execute("DELETE FROM #{SCHEMA}.alert_events WHERE alert_id IN (SELECT id FROM #{SCHEMA}.alerts WHERE cleared_at < #{before})")
        conn.execute("DELETE FROM #{SCHEMA}.alerts WHERE cleared_at < #{before}")
        conn.execute("DELETE FROM #{SCHEMA}.alert_events e WHERE created_at < #{before} AND NOT EXISTS (SELECT 1 FROM #{SCHEMA}.alerts a WHERE a.id = e.alert_id)")
      end
      ran(conn, PRUNE, now)
    end

    def ran(conn, name, now, took: nil, error: nil)
      id = Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_alert_check:#{name}")
      at = conn.quote(now.utc.iso8601(6))
      conn.exec_query(<<~SQL, 'alert_checks', [ id, name, took, error ])
        INSERT INTO #{SCHEMA}.alert_checks (id, name, ran_at, took, error, created_at, updated_at)
        VALUES ($1, $2, #{at}, $3, $4, #{at}, #{at})
        ON CONFLICT (id) DO UPDATE SET ran_at = EXCLUDED.ran_at, took = EXCLUDED.took, error = EXCLUDED.error, updated_at = EXCLUDED.updated_at
      SQL
    end

    # -- writing

    # Opens, updates or reopens the alert `key` (this node's, for a node
    # kind). Unchanged: nothing written, but an event's raised_at (expire's
    # clock, a quiet column) moves.
    def write(key, message, level: nil, details: nil, record: nil, check: nil, now: Time.now)
      conn = ActiveRecord::Base.connection
      kind = settings.kind_for(kind_of(key))
      level = (level || kind.level).to_s
      raise ArgumentError, "#{key}: level #{LEVELS.join(', ')}, not #{level.inspect}" unless LEVELS.include?(level)
      here = kind.node? ? node : nil
      id = id_for(key)
      message = message.to_s.truncate(10_000)
      details = JSON.generate(details.as_json || {})
      record_type = record&.class&.base_class&.name
      record_id = record&.id&.to_s
      at = conn.quote(now.utc.iso8601(6))
      row = conn.select_one("SELECT cleared_at, message, level, details::text AS details, record_type, record_id, check_name FROM #{SCHEMA}.alerts WHERE id = #{conn.quote(id)}")
      unless row
        inserted = conn.exec_query(<<~SQL, 'alerts', [ id, key, kind.name, here, check, level, message, details, record_type, record_id ])
          INSERT INTO #{SCHEMA}.alerts (id, key, kind, node, check_name, level, message, details, record_type, record_id, opened_at, raised_at, created_at, updated_at)
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb, $9, $10, #{at}, #{at}, #{at}, #{at})
          ON CONFLICT (id) DO NOTHING RETURNING id
        SQL
        if inserted.rows.any?
          event(conn, id, 'opened', message, now)
          return :opened
        end
        row = conn.select_one("SELECT cleared_at, message, level, details::text AS details, record_type, record_id, check_name FROM #{SCHEMA}.alerts WHERE id = #{conn.quote(id)}")
      end
      if row['cleared_at']
        conn.exec_query(<<~SQL, 'alerts', [ id, check, level, message, details, record_type, record_id ])
          UPDATE #{SCHEMA}.alerts SET check_name = $2, level = $3, message = $4, details = $5::jsonb, record_type = $6, record_id = $7,
            opened_at = #{at}, raised_at = #{at}, cleared_at = NULL, notified_at = NULL, acknowledged_at = NULL, acknowledged_by_id = NULL,
            lock_version = lock_version + 1, updated_at = #{at}
          WHERE id = $1
        SQL
        event(conn, id, 'reopened', message, now)
        return :reopened
      end
      same = row['message'] == message && row['level'] == level && JSON.parse(row['details'].to_s) == JSON.parse(details) &&
             row['record_type'] == record_type && row['record_id'] == record_id && row['check_name'] == check
      if same
        conn.execute("UPDATE #{SCHEMA}.alerts SET raised_at = #{at} WHERE id = #{conn.quote(id)}") unless check
        return :unchanged
      end
      conn.exec_query(<<~SQL, 'alerts', [ id, check, level, message, details, record_type, record_id ])
        UPDATE #{SCHEMA}.alerts SET check_name = $2, level = $3, message = $4, details = $5::jsonb, record_type = $6, record_id = $7,
          raised_at = #{at}, lock_version = lock_version + 1, updated_at = #{at}
        WHERE id = $1
      SQL
      :updated
    end

    # Acknowledged by `user`: no more repeats until it clears. False when
    # it's no longer on, or already acknowledged.
    def acknowledge!(alert, user, now: Time.now)
      conn = ActiveRecord::Base.connection
      at = conn.quote(now.utc.iso8601(6))
      done = conn.exec_update(<<~SQL, 'alerts', [ alert.id, user&.id ])
        UPDATE #{SCHEMA}.alerts SET acknowledged_at = #{at}, acknowledged_by_id = $2, lock_version = lock_version + 1, updated_at = #{at}
        WHERE id = $1 AND cleared_at IS NULL AND acknowledged_at IS NULL
      SQL
      return false unless done.positive?
      event(conn, alert.id, 'acknowledged', alert.message, now, user: user)
      true
    end

    def clear_row(id, event: 'cleared', user: nil, now: Time.now)
      conn = ActiveRecord::Base.connection
      at = conn.quote(now.utc.iso8601(6))
      row = conn.select_one(<<~SQL)
        UPDATE #{SCHEMA}.alerts SET cleared_at = #{at}, lock_version = lock_version + 1, updated_at = #{at}
        WHERE id = #{conn.quote(id)} AND cleared_at IS NULL RETURNING message, opened_at
      SQL
      return false if row.nil?
      event(conn, id, event, row['message'], now, user: user, event_id: end_event_id(id, row['opened_at']))
      true
    end

    # The event ending a life of the alert (cleared, by hand, expired): one
    # id per life (the alert and when it opened), so two nodes ending it at
    # once (two clearing a cluster alert while neither was the primary)
    # write the same row, which replication keeps once (two lives of one
    # id: no conflict), not two 'cleared' in its history.
    def end_event_id(id, opened_at)
      opened = opened_at.is_a?(String) ? Time.zone.parse(opened_at) : opened_at
      Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_alert_end:#{id}/#{opened&.utc&.iso8601(6)}")
    end

    def event(conn, id, event, message, now, user: nil, event_id: nil)
      conn.exec_query(<<~SQL, 'alert_events', [ event_id || SecureRandom.uuid, id, event, message, node, user&.id ])
        INSERT INTO #{SCHEMA}.alert_events (id, alert_id, event, message, node, user_id, created_at)
        VALUES ($1, $2, $3, $4, $5, $6, #{conn.quote(now.utc.iso8601(6))})
        ON CONFLICT (id) DO NOTHING
      SQL
    end

    # The block on a connection of its own (another thread's: the caller's
    # transaction neither holds nor rolls it back). In tests, where the pool
    # pins the test's connection for every thread, that one.
    def separately(&block)
      return block.call unless ActiveRecord::Base.connection.transaction_open?
      Thread.new do
        Thread.current.report_on_exception = false # (raised in the caller: value)
        ActiveRecord::Base.connection_pool.with_connection { block.call }
      end.value
    end

    def table?(conn)
      @table = conn.select_value("SELECT to_regclass('#{SCHEMA}.alert_checks') IS NOT NULL").then { |v| [ true, 't', 'true' ].include?(v) } if @table.nil?
      @table
    end

    def log(message) = (defined?(Rails) && Rails.logger ? Rails.logger.error("[vs-alerts] #{message}") : warn("[vs-alerts] #{message}"))
  end
end
