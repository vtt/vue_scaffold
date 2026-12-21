# WebSocket transport for the scaffold: the connection is the session.
#
# A socket is opened with the browser's session cookie (set by the HTTP login)
# and identifies the user once. Every command is then addressed by path and
# verb (VueScaffold::Paths: model, action, id), re-checks the user and
# session, and runs through VueScaffold::Handler, so permissions and session
# changes apply on the next command. Actions a model serves over HTTP only
# (Model.vs_http_actions, vs_download_actions: uploads, downloads, login/logout) are answered 405.
module VueScaffold::Cable

  # headers: the vs-* values an HTTP response would carry (status text, user,
  # locale, session login/timeout), for clients that read them from replies.
  Result = Struct.new(:status, :status_text, :json, :headers, keyword_init: true)

  module_function

  def session_key = Rails.application.config.session_options[:key]

  # The session record behind a session cookie value, or nil.
  def session_record(cookie_value)
    return if cookie_value.blank?
    sid = Rack::Session::SessionId.new(cookie_value)
    # (the public id only for sessions stored before private ids; never a
    # stored private id handed in as the cookie, like the store itself)
    ActiveRecord::SessionStore::Session.find_by(session_id: sid.private_id) ||
      (ActiveRecord::SessionStore::Session.find_by(session_id: sid.public_id) unless sid.public_id.start_with?('2::'))
  end

  # The user a session record authenticates, applying the same rules as an
  # HTTP request (VueScaffold::Authentication): enabled user, idle timeout
  # (immutable users never expire), no pending forced password change.
  def authenticate(record)
    data = record&.data || {}
    user = VueScaffold::User.signed_in.find_by(id: data['user_id'], enabled: true) if data['user_id'] # (not its picture)
    return unless user
    return if data['auth'] == 'local' && user.force_password_change && !user.immutable
    return if !user.immutable && Time.now.to_i - data['timestamp'].to_i > VueScaffold::Security.timeout.to_i
    user
  end

  # Whether the session had a signed-in user who no longer counts (expired,
  # disabled, a forced password change): 401, so the client asks to sign in
  # again, rather than going on as a visitor.
  def signed_out?(record)
    (record&.data || {})['user_id'].present? && authenticate(record).nil?
  end

  # Drops the sockets of the given sessions (stored session ids). reconnect:
  # true lets the browser open them again (a sign-in: with its new session).
  def disconnect_sessions(session_ids, reconnect: false)
    Array(session_ids).compact.each do |sid|
      ActionCable.server.remote_connections.where(session_id: sid).disconnect(reconnect: reconnect)
    end
  rescue StandardError => e
    VueScaffold.debug("cable disconnect failed: #{e.message}")
  end

  # Drops every socket of a user (e.g. when the user is disabled).
  def disconnect_user(user)
    disconnect_sessions(ActiveRecord::SessionStore::Session.where("data->>'user_id' = ?", user.id.to_s).pluck(:session_id))
  end

  # Session data for the handler (page size, preferences, simulated user, ...),
  # written through to the session record so it survives reloads and is shared
  # with HTTP requests of the same session. Each write changes only its own
  # keys, in the database (jsonb || and -): never the whole row as this
  # command read it, which would undo what an HTTP request of the session
  # wrote meanwhile (a confirmation, a passkey's challenge, a sign-in step).
  class SessionStore
    def initialize(record)
      @record = record
    end

    attr_reader :record

    # Like a Rack session id: Session.authorized_query matches the stored id.
    SessionId = Struct.new(:private_id, :public_id) do
      def to_s = public_id
    end

    def id = SessionId.new(@record.session_id, @record.session_id)

    def [](key) = data[key.to_s]
    def key?(key) = data.key?(key.to_s)
    def to_h = data.dup

    def []=(key, value)
      return value if data[key.to_s] == value
      merge!(key.to_s => value)
      value
    end

    # Writes several keys with one statement (the row's other keys as they are now)
    def merge!(values)
      values = values.transform_keys(&:to_s)
      return if values.all? { |k, v| data[k] == v }
      write("data = COALESCE(data, '{}'::jsonb) || CAST(? AS jsonb)", values.to_json)
      held(data.merge(values))
    end

    # Records a command's activity (Security > Sessions, and the idle timeout,
    # which reads the timestamp). Written at once when the address or client
    # changed; otherwise at most every ACTIVITY_INTERVAL, not on every command:
    # each write is a database write per click. A session may then time out up
    # to that interval early, never while its user keeps working.
    def record_activity(ip_address:, client:, url:, now: Time.now.to_i)
      values = { 'ip_address' => ip_address, 'client' => client }
      moved = values.any? { |k, v| data[k] != v }
      return false unless moved || now - data['timestamp'].to_i >= SessionStore.activity_interval
      merge!(values.merge('url' => url, 'timestamp' => now))
      true
    end

    # 60 seconds, or a tenth of the idle timeout when that is shorter
    def self.activity_interval = [ 60, VueScaffold::Security.timeout.to_i / 10 ].min

    def delete(key)
      return unless data.key?(key.to_s)
      value = data[key.to_s]
      write('data = COALESCE(data, \'{}\'::jsonb) - CAST(? AS text)', key.to_s)
      held(data.except(key.to_s))
      value
    end

    private

    def data = (@record.data ||= {})

    # the row changed in the database alone (its other keys untouched)
    def write(sql, value)
      @record.class.where(@record.class.primary_key => @record.id).update_all([ "#{sql}, updated_at = ?", value, Time.now ])
    end

    # what this command sees now, without a write of its own
    def held(values)
      @record.data = values
      @record.clear_attribute_changes([ :data ])
    end
  end

  # Routes one scaffold command (path + verb + params) the way the router
  # would route the HTTP request, and runs it through the handler.
  class Dispatcher
    # session_record:      the connection's session row (re-read per command)
    # ip, base_url, client: connection details, recorded in the session like
    #                       HTTP requests do (Security > Sessions)
    def initialize(session_record:, ip: nil, base_url: nil, client: nil)
      @session_record = session_record
      @ip = ip
      @base_url = base_url
      @client = client
    end

    # origin: the connection's live-update token (changes made by this command carry it)
    # view: the screen that sent the command (the client's vs-id), carried as well
    # Keeps the session active (the client's "extend session"): re-checks it
    # and records the activity. Returns the user, or nil if the session is gone.
    def touch
      @session_record = ActiveRecord::SessionStore::Session.find_by(id: @session_record.id)
      user = VueScaffold::Cable.authenticate(@session_record)
      SessionStore.new(@session_record).merge!(timestamp: Time.now.to_i) if user
      user
    end

    def call(path:, verb: 'GET', params: {}, navbar_cache_key: nil, i18n_cache_key: nil, origin: nil, view: nil, time_zone: nil)
      # Fresh row every command (the session model caches decoded data across
      # reload); a deleted session or a logout is noticed immediately.
      @session_record = ActiveRecord::SessionStore::Session.find_by(id: @session_record.id)
      return Result.new(status: 401, json: nil) unless @session_record # the session is gone
      current_user = VueScaffold::Cable.authenticate(@session_record) # nil: a visitor (public models only)
      return Result.new(status: 401, json: nil) if current_user.nil? && VueScaffold::Cable.signed_out?(@session_record)
      verb = verb.to_s.upcase
      target = VueScaffold::Paths.resolve(path, verb)
      return Result.new(status: 404, json: nil) unless target
      model = target.model
      action = target.action
      return Result.new(status: 405, json: nil) if model.vs_http_only?(action, target.id)
      VueScaffold::Translations.prepare!
      VueScaffold::Models::Configuration.seed! # the gem's settings, once
      VueScaffold::AuditPartitions.ensure_daily! # months ahead

      store = SessionStore.new(@session_record)
      user = VueScaffold::User.simulation_target(current_user, store['simulated_user_id']) || current_user # (an admin no more: no simulation)
      current_user.simulated_user = user if current_user && user != current_user
      all_params = ActionController::Parameters.new(params.to_h.merge({ id: target.id, locale: target.locale }.compact).deep_stringify_keys)
      locale = target.locale.presence || I18n.default_locale
      I18n.with_locale(I18n.available_locales.map(&:to_s).include?(locale.to_s) ? locale : I18n.default_locale) do
        VueScaffold::RequestContext.with_request_data(ip: @ip, session: store, user: current_user, time_zone: time_zone) do
          VueScaffold::Audit.set(operator: nil, user_id: current_user&.id, user_login: current_user&.login)
          VueScaffold::Live.with_origin(origin, view) do
            run(model, action, all_params, path, verb, user, current_user, store, navbar_cache_key, i18n_cache_key)
          rescue VueScaffold::Replication::NotExclusive, VueScaffold::Replication::PrimaryLost => e # (on_primary: as a controller answers, replication-routing.md §6.2)
            Result.new(status: 503, status_text: e.message, json: { error: e.message }, headers: e.is_a?(VueScaffold::Replication::NotExclusive) ? { 'retry-after' => '60' } : {})
          end
        end
      end
    ensure
      # The session row reflects the activity once the command has finished
      # (throttled: SessionStore#record_activity).
      if store && current_user
        store.record_activity(ip_address: @ip.to_s, client: @client, url: "#{@base_url}#{path.to_s.split('?').first}")
      end
    end

    private

    def run(model, action, params, path, verb, user, current_user, store, navbar_cache_key, i18n_cache_key)
      handler = VueScaffold::Handler.new(model: model, action: action, params: params, session: store,
                                         path: path.split('?').first, verb: verb, user: user, current_user: current_user)
      result = handler.prepare || handler.perform(action)
      json = result.json && VueScaffold::ClientPayload.build(user: user, current_user: current_user, session: store,
                                                             navbar_cache_key: navbar_cache_key, i18n_cache_key: i18n_cache_key).merge(result.json)
      headers = { 'vs-user' => user&.login.to_s, 'vs-env' => Rails.env.to_s, 'vs-locale' => I18n.locale.to_s,
                  'vs-session-login' => current_user&.login.to_s, 'vs-session-timeout' => VueScaffold::Security.timeout.to_i.to_s }
      headers['vs-status'] = handler.status if handler.status
      Result.new(status: Rack::Utils.status_code(result.status), status_text: handler.status, json: json, headers: headers)
    end
  end
end
