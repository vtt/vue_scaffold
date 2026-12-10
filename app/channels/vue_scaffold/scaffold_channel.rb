# Scaffold commands over the WebSocket. The client performs `request` with
#
#   { id: <request id>, path: '/en/email/domains', method: 'GET',
#     params: { ... }, navbar_cache_key: ..., i18n_cache_key: ... }
#
# and receives { id:, status:, status_text:, json:, headers: } (status and
# vs-* headers as an HTTP response would have them).
# Requests that must stay on HTTP are answered with 405.
#
# Live updates: on subscribe the client receives { type: 'hello', by: } (this
# connection's token: signals for its own changes carry it); `watch` with { models: [...] }
# streams change signals for the models it shows (VueScaffold::Live), and the
# user's own stream carries { type: 'permissions' }.
class VueScaffold::ScaffoldChannel < ActionCable::Channel::Base
  IDLE_CHECK_INTERVAL = 60

  periodically :close_if_idle, every: IDLE_CHECK_INTERVAL

  def subscribed
    # a visitor has no user stream; rights that change drop the model streams
    # the user may list no more (the client reloads, and watches again)
    if connection.current_user
      stream_for(connection.current_user, coder: ActiveSupport::JSON) { |message| user_signal(message) }
    elsif visitor_key
      # a visitor: their own stream (an import they make reports there)
      stream_from(VueScaffold::Live.visitor_stream(visitor_key), coder: ActiveSupport::JSON) { |message| user_signal(message) }
    end
    # client settings, for everyone; and the Anonymous group's grants changed
    # (everyone holds them): the model streams are checked again, as for a
    # user's own grants
    stream_from(VueScaffold::Live::SETTINGS_STREAM, coder: ActiveSupport::JSON) { |message| user_signal(message) }
    @watched = []
    @origin = SecureRandom.hex(8)
    transmit({ type: 'hello', by: @origin })
    # the user's imports (connected again, another browser): running ones,
    # and results not seen yet
    VueScaffold::Serialization::Pending.statuses(import_owner).each do |status|
      transmit(status.except('user', 'kind').merge('type' => status['kind'] == 'export' ? 'export' : 'import')) # (and exports: VueScaffold::ExportJob)
    end
  end

  # An import's result seen in one of the user's browsers: gone, and the
  # others drop it too.
  # (an export's too: downloaded in one browser, the others drop it)
  def import_seen(data)
    owner = import_owner
    status = VueScaffold::Serialization::Pending.seen!(data['id'].to_s, owner)
    return unless status
    message = { type: status['kind'] == 'export' ? 'export' : 'import', id: data['id'].to_s, state: 'seen' }
    owner.is_a?(String) ? ActionCable.server.broadcast(VueScaffold::Live.visitor_stream(owner), message) : VueScaffold::ScaffoldChannel.broadcast_to(owner, message)
  end

  # Streams change signals for the given models, limited to models the user
  # may list (as stored now; the one a site admin simulates, if any); models
  # no longer given stop streaming.
  def watch(data)
    record = ActiveRecord::SessionStore::Session.find_by(id: connection.session_record.id)
    user = VueScaffold::Cable.authenticate(record) # nil: a visitor (public models)
    return connection.close(reason: 'unauthorized', reconnect: false) if record.nil? || (user.nil? && VueScaffold::Cable.signed_out?(record))
    simulated = VueScaffold::User.simulation_target(user, record.data['simulated_user_id'])
    follow_simulated(simulated)
    user = simulated || user
    models = Array(data['models']).map { |name| name.to_s.safe_constantize }.select do |model|
      model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded? && model.list_authorized_for?(user)
    end.map(&:name).uniq
    (@watched - models).each { |name| stop_stream_from VueScaffold::Live.stream_for_model(name) }
    (models - @watched).each { |name| stream_from VueScaffold::Live.stream_for_model(name) }
    @watched = models
  end

  def request(data)
    connection.touch_activity!
    result = dispatcher.call(path: data['path'].to_s, verb: data['method'] || 'GET', params: data['params'] || {},
                             navbar_cache_key: data['navbar_cache_key'], i18n_cache_key: data['i18n_cache_key'], origin: @origin,
                             view: data['view'], time_zone: data['time_zone'])
    transmit({ id: data['id'], status: result.status, status_text: result.status_text, json: result.json, headers: result.headers || {} })
    connection.close(reason: 'unauthorized', reconnect: false) if result.status == 401
  rescue StandardError => e
    server_error(data, e)
  end

  # Keep-alive ("extend session"): { id: } -> { id:, status:, headers: }.
  def ping(data)
    connection.touch_activity!
    user = dispatcher.touch
    headers = user ? { 'vs-session-login' => user.login, 'vs-session-timeout' => VueScaffold::Security.timeout.to_i.to_s } : {}
    transmit({ id: data['id'], status: user ? 200 : 401, headers: headers })
    connection.close(reason: 'unauthorized', reconnect: false) unless user
  rescue StandardError => e
    server_error(data, e)
  end

  # A value as the log shows it: long strings (a file in base64) shortened.
  def self.loggable(value)
    case value
    when Hash then value.transform_values { |v| loggable(v) }
    when Array then value.map { |v| loggable(v) }
    when String then value.length > 256 ? "#{value[0, 32]}... (#{value.length} characters)" : value
    else value
    end
  end

  private

  # Each command's log line (Action Cable logs its data): without files.
  def action_signature(action, data) = super(action, self.class.loggable(data))

  # A failing command still gets an answer (500, as over HTTP), so the
  # client does not wait for it until it times out.
  def server_error(data, error)
    Rails.error.report(error, handled: true, context: { path: data['path'], method: data['method'] })
    logger.error("#{error.class}: #{error.message}\n#{Array(error.backtrace).first(10).join("\n")}")
    transmit({ id: data['id'], status: 500, status_text: nil, json: nil, headers: {} })
  end

  # While a site admin simulates someone, that user's rights signals come too
  # (their streams follow the simulated user's rights).
  def follow_simulated(simulated)
    return if simulated&.id == @simulated&.id
    stop_stream_for(@simulated) if @simulated
    stream_for(simulated, coder: ActiveSupport::JSON) { |message| user_signal(message) } if simulated
    @simulated = simulated
  end

  # a visitor's key (their session's), for the imports they make
  def visitor_key = (@visitor_key ||= VueScaffold::Live.visitor_key(connection.session_record&.session_id))

  # whose imports this connection shows: the person signed in, or the visitor's session
  def import_owner = connection.current_user || visitor_key

  def user_signal(message)
    watch('models' => @watched) if message['type'] == 'permissions'
    transmit message
  end

  def dispatcher
    @dispatcher ||= begin
      request = ActionDispatch::Request.new(connection.env)
      VueScaffold::Cable::Dispatcher.new(session_record: connection.session_record, ip: request.remote_ip,
                                         base_url: request.base_url, client: request.user_agent)
    end
  end

  # Server-side idle logout (immutable users never time out).
  def close_if_idle
    return if connection.current_user.nil? || connection.current_user.immutable # visitors: no idle logout
    connection.close(reason: 'idle', reconnect: false) if connection.idle_seconds > VueScaffold::Security.timeout.to_i
  end
end
