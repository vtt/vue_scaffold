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
  def perform(token, options)
    options = options.stringify_keys
    model = options['model'].to_s.safe_constantize
    current_user = VueScaffold::User.unscoped.find_by(id: options['current_user_id'], enabled: true)
    user = options['user_id'] == options['current_user_id'] ? current_user : VueScaffold::User.unscoped.find_by(id: options['user_id'], enabled: true)
    return unless model && user && current_user
    current_user.simulated_user = user unless user == current_user
    path = VueScaffold::Serialization::Pending.find(token, user: user, model: model)
    return notify(current_user, token, 'done', message: failure([ I18n.t('serialization.upload_gone') ])) unless path
    I18n.with_locale(options['locale'].presence || I18n.default_locale) do
      parent, association = nesting(options['nesting'])
      last = 0
      progress = lambda do |fraction, records|
        next if Time.now.to_f - last < PROGRESS_INTERVAL
        last = Time.now.to_f
        notify(current_user, token, 'running', percent: (fraction * 100).floor, records: records)
      end
      result = VueScaffold::RequestContext.with_request_data(ip: options['ip'].to_s, session: {}, user: current_user) do
        VueScaffold::Audit.set(operator: nil, user_id: current_user.id, user_login: current_user.login)
        VueScaffold::Serialization::Importer.new(user, overwrite: options['overwrite'], progress: progress).import(model, path, parent: parent, association: association)
      end
      notify(current_user, token, 'done', ok: result.ok?, model: model.name, message: result.ok? ? success(result) : failure(result.errors))
    end
  rescue StandardError => e
    notify(current_user, token, 'done', ok: false, message: failure([ e.message ])) if current_user
    raise
  ensure
    VueScaffold::Serialization::Pending.delete(token)
  end

  private

  def nesting(value)
    return [ nil, nil ] unless value.is_a?(Hash) && value['parent'].present?
    parent_model = value['parent'].to_s.safe_constantize
    parent = parent_model&.unscoped&.find_by(id: value['parent_id'])
    association = parent_model&.reflections&.[](value['association'].to_s)
    parent && association ? [ parent, association ] : [ nil, nil ]
  end

  def notify(user, token, state, **data)
    VueScaffold::ScaffoldChannel.broadcast_to(user, { type: 'import', id: token, state: state }.merge(data))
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
