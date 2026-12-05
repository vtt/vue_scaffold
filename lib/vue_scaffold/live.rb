# Live updates: small signals pushed to open clients when data they show
# changes. Signals carry no field values; clients re-request what they show
# through their own authorization.
#
#   { type: 'change', model: 'Email::Alias', id:, action: 'created'|'updated'|'deleted', by:, view: }
#   { type: 'change', model: 'Email::Domain', id:, action: 'related', by:, view: }   # a child changed
#   { type: 'permissions' }                                                  # to one user
#   { type: 'settings', settings: { 'panel_popout' => true } }               # to everyone
#
# Settings signals are the exception that carries values: the client
# settings (VueScaffold::Models::Configuration::CLIENT_SETTINGS), which every
# page receives with the page anyway.
#
# `by` identifies where the change came from (the socket connection, or the
# HTTP session), and `view` the screen in it that made the change (the
# client's vs-id), so that screen, which updated itself, can skip the signal
# while the connection's other screens (a dialog's change shown in a list)
# still refresh.
module VueScaffold::Live
  module_function

  SETTINGS_STREAM = 'vue_scaffold:settings'

  def stream_for_model(name) = "vue_scaffold:changes:#{name}"

  # A visitor's own key and stream, from their session's id (the database's:
  # the same for the HTTP request and the socket): an import a visitor makes
  # reports to their browser only. The id itself never travels.
  def visitor_key(session_id) = (Digest::SHA256.hexdigest("vue_scaffold:visitor:#{session_id}") if session_id.present?)
  def visitor_stream(key) = "vue_scaffold:visitor:#{key}"

  # the database id of a request's session (Rails' session, or the socket's store)
  def session_id_of(session)
    id = session.try(:id)
    id.respond_to?(:private_id) ? id.private_id : id.to_s
  end

  def session_token(session_id)
    return if session_id.blank?
    Digest::SHA256.hexdigest("vue_scaffold:#{session_id}")[0, 16]
  end

  # Origin of the current change: the socket connection running the command
  # (so other tabs of the same session still receive it), else the session
  # behind the HTTP request.
  def current_token
    return Thread.current[:vue_scaffold_origin] if Thread.current[:vue_scaffold_origin]
    id = Thread.current[:current_session].try(:id)
    session_token(id.respond_to?(:private_id) ? id.private_id : id.to_s)
  end

  def with_origin(token, view = nil)
    previous = [ Thread.current[:vue_scaffold_origin], Thread.current[:vue_scaffold_view] ]
    Thread.current[:vue_scaffold_origin] = token
    Thread.current[:vue_scaffold_view] = view.presence
    yield
  ensure
    Thread.current[:vue_scaffold_origin], Thread.current[:vue_scaffold_view] = previous
  end

  # The screen behind the current change (the request's vs-id), if any.
  def current_view = Thread.current[:vue_scaffold_view]

  # Signals a committed change of a scaffolded record, and a 'related' change
  # to the parent records it belongs to (counts and nested lists there).
  def changed(record, action)
    by = current_token
    broadcast(record.class.name, record.id, action, by, current_view)
    parents(record).each { |model, id| broadcast(model, id, 'related', by, current_view) } if record.class.vs_live_parents?
  rescue StandardError => e
    VueScaffold.debug("live signal failed: #{e.message}")
  end

  # Signals changes made without callbacks (bulk import, update_all).
  def changed_ids(model, ids, action)
    by = current_token
    Array(ids).each { |id| broadcast(model.name, id, action, by, current_view) }
  rescue StandardError => e
    VueScaffold.debug("live signal failed: #{e.message}")
  end

  # Tells users their permissions changed (navigation and views reload).
  def permissions_changed(user_ids)
    VueScaffold::User.unscoped.where(id: Array(user_ids).compact.uniq).find_each do |user|
      VueScaffold::ScaffoldChannel.broadcast_to(user, { type: 'permissions' })
    end
  rescue StandardError => e
    VueScaffold.debug("live permissions signal failed: #{e.message}")
  end

  # Tells every open page that client settings changed.
  # Tells every open page (visitors' too) that permissions changed: the
  # Anonymous group's, which everyone holds.
  def everyone_permissions_changed
    ActionCable.server.broadcast(SETTINGS_STREAM, { type: 'permissions' })
  rescue StandardError => e
    VueScaffold.debug("live permissions signal failed: #{e.message}")
  end

  def settings_changed(settings)
    ActionCable.server.broadcast(SETTINGS_STREAM, { type: 'settings', settings: settings })
  rescue StandardError => e
    VueScaffold.debug("live settings signal failed: #{e.message}")
  end

  def broadcast(model, id, action, by, view = nil)
    ActionCable.server.broadcast(stream_for_model(model), { type: 'change', model: model, id: id, action: action, by: by, view: view })
  end

  # [model name, id] of scaffolded parents, before and after a parent change.
  def parents(record)
    record.class.reflect_on_all_associations(:belongs_to).flat_map do |assoc|
      keys = [ assoc.foreign_key.to_s ]
      keys << assoc.foreign_type.to_s if assoc.polymorphic?
      current = parent_ref(record, assoc, keys) { |k| record[k] }
      previous = parent_ref(record, assoc, keys) { |k| record.attribute_before_last_save(k) } if keys.any? { |k| record.saved_change_to_attribute?(k) }
      [ current, previous ].compact
    end.uniq
  end

  def parent_ref(record, assoc, keys)
    id = yield(keys[0])
    return if id.blank?
    klass = assoc.polymorphic? ? yield(keys[1]).to_s.safe_constantize : assoc.klass
    [ klass.name, id ] if klass.respond_to?(:vs_scaffolded?) && klass.vs_scaffolded?
  rescue NameError
    nil
  end
end
