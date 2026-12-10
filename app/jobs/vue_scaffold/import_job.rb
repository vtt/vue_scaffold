# Runs an import (Export/Import, VueScaffold::Serialization) in the
# background: the uploaded file is read from disk, a chunk at a time, as the
# user who uploaded it (the file's records checked for their "deserialize"),
# and its progress and result are sent to that user's socket
# (ScaffoldChannel: { type: 'import', id:, state: 'running' | 'done', ... }).
#
# On config.import_queue_adapter (:async by default: a thread in the web
# process; nil: the app's own adapter).
class VueScaffold::ImportJob < ActiveJob::Base
  queue_as :default

  PROGRESS_INTERVAL = 1.0 # seconds between progress messages

  ADAPTERS = Concurrent::Map.new # (one per setting: an :async adapter is a thread pool)

  def self.queue_adapter
    adapter = VueScaffold.config.import_queue_adapter
    return super unless adapter
    return adapter unless adapter.is_a?(Symbol) || adapter.is_a?(String)
    ADAPTERS.compute_if_absent(adapter.to_s) { ActiveJob::QueueAdapters.lookup(adapter).new }
  end

  # options: user_id (who imports), current_user_id (who is signed in: the
  # same, or the site admin simulating them), model, overwrite, locale, ip,
  # nesting ({ parent:, parent_id:, association: }: under a parent row)
  # The request authorized queuing the import; the import itself starts
  # here, so every run (the first, and any rerun after a failure: a restart,
  # a database error) authorizes it first, as things are now (allowed?), and
  # then imports, judging the file's records by the rights it starts with.
  def perform(token, options)
    options = options.stringify_keys
    model = options['model'].to_s.safe_constantize
    return unless model
    visitor = options['visitor'].presence # a visitor's import (the Anonymous group's grants): their session's key
    if visitor
      user = current_user = nil
      owner = recipient = visitor
    else
      current_user = VueScaffold::User.unscoped.find_by(id: options['current_user_id'])
      user = options['user_id'] == options['current_user_id'] ? current_user : VueScaffold::User.unscoped.find_by(id: options['user_id'])
      return unless user && current_user
      current_user.simulated_user = user unless user == current_user
      owner = user
      recipient = current_user
    end
    pending = VueScaffold::Serialization::Pending
    path = pending.find(token, user: owner, model: model)
    return notify(recipient, token, 'done', message: failure([ I18n.t('serialization.upload_gone') ])) unless path
    I18n.with_locale(options['locale'].presence || I18n.default_locale) do
      @label = VueScaffold.human_model_name(model, count: 2) # (what's imported, beside its progress)
      parent, association = nesting(options['nesting'])
      unless allowed?(current_user, user, model, parent, association, options['nesting'])
        pending.delete(token)
        return notify(recipient, token, 'done', ok: false, message: failure([ I18n.t('serialization.import_refused') ]))
      end
      last = 0
      progress = lambda do |fraction, records|
        next if Time.now.to_f - last < PROGRESS_INTERVAL
        last = Time.now.to_f
        notify(recipient, token, 'running', percent: (fraction * 100).floor, records: records)
      end
      result = VueScaffold::RequestContext.with_request_data(ip: options['ip'].to_s, session: {}, user: current_user) do
        VueScaffold::Audit.set(operator: nil, user_id: current_user&.id, user_login: current_user&.login) # (a visitor: none, the IP only)
        VueScaffold::Serialization::Importer.new(user, overwrite: options['overwrite'], progress: progress).import(model, path, parent: parent, association: association)
      end
      pending.delete(token) # done (imported, or refused with its reasons): the file goes
      notify(recipient, token, 'done', ok: result.ok?, model: model.name, message: result.ok? ? success(result) : failure(result.errors))
    end
  rescue StandardError => e
    # failed: the file stays for a rerun (its queue may run the job again)
    notify(recipient, token, 'done', ok: false, message: failure([ e.message ])) if recipient
    raise
  end

  private

  # What the request checked, as things are now: the person signed in
  # (enabled; a simulation still allowed), the import's permission on the
  # model, and the parent row of a nested import.
  def allowed?(current_user, user, model, parent, association, nesting)
    if current_user.nil? # a visitor: the Anonymous group's grants (below)
      nil
    elsif !current_user.enabled
      return false
    elsif user != current_user
      return false unless VueScaffold::User.simulation_target(current_user, user.id) == user
    else
      return false unless user.enabled
    end
    return false if nesting.is_a?(Hash) && nesting['parent'].present? && !(parent && association) # (the parent row is gone)
    options = parent ? { nesting: nesting, nesting_parent: parent } : {}
    return false unless model.deserialize_authorized_for?(user, nil, options)
    return true unless parent && parent.respond_to?(:authorized_for?)
    parent.authorized_for?(user, 'read')
  end

  def nesting(value)
    return [ nil, nil ] unless value.is_a?(Hash) && value['parent'].present?
    parent_model = value['parent'].to_s.safe_constantize
    parent = parent_model&.unscoped&.find_by(id: value['parent_id'])
    association = parent_model&.reflections&.[](value['association'].to_s)
    parent && association ? [ parent, association ] : [ nil, nil ]
  end

  # to every browser of the person signed in, and kept for the ones that
  # connect later (Serialization::Pending.statuses: until its result is seen)
  def notify(recipient, token, state, **data)
    data = { label: @label }.compact.merge(data)
    VueScaffold::Serialization::Pending.write_status(token, recipient, { state: state }.merge(data))
    message = { type: 'import', id: token, state: state }.merge(data)
    if recipient.is_a?(String) # a visitor's session
      ActionCable.server.broadcast(VueScaffold::Live.visitor_stream(recipient), message)
    else
      VueScaffold::ScaffoldChannel.broadcast_to(recipient, message)
    end
  rescue StandardError => e
    VueScaffold.debug("import signal failed: #{e.message}")
  end

  def success(result)
    lines = result.counts.map do |name, c|
      label = (model = name.safe_constantize) ? VueScaffold.human_model_name(model, count: 2) : name
      "<li>#{ERB::Util.h(label)}: #{ERB::Util.h(I18n.t('serialization.counts', created: c[:created], updated: c[:updated], skipped: c[:skipped]))}</li>"
    end
    { 'css_class' => 'is-success', 'label' => I18n.t('serialization.success'), 'text' => "<ul>#{lines.join}</ul>" }
  end

  def failure(errors)
    { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.failure'),
      'text' => "<p>#{ERB::Util.h(I18n.t('serialization.nothing_changed'))}</p><ul>#{errors.first(50).map { |e| "<li>#{ERB::Util.h(e)}</li>" }.join}</ul>" }
  end
end
