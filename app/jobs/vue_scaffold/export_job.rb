# Makes an export (Export from a screen, VueScaffold::Serialization) in the
# background: the records the user may export, written to a file
# (Serialization::Exports) as the user who asked, its progress and its link
# sent to that user's socket (ScaffoldChannel: { type: 'export', id:, state:
# 'queued' | 'running' | 'done', records:, url:, filename:, ok:, message: });
# their browser downloads it when it's ready (serialize_download), within
# Exports::READY_TTL. The request no longer waits for it: no thread held for
# minutes, no proxy timing it out halfway.
#
# On config.export_queue_adapter (:async by default: a thread in the web
# process; nil: the app's own adapter).
class VueScaffold::ExportJob < ActiveJob::Base
  queue_as :default

  PROGRESS_INTERVAL = 1.0 # seconds between progress messages

  ADAPTERS = Concurrent::Map.new # (one per setting: an :async adapter is a thread pool)

  def self.queue_adapter
    adapter = VueScaffold.config.export_queue_adapter
    return super unless adapter
    return adapter unless adapter.is_a?(Symbol) || adapter.is_a?(String)
    ADAPTERS.compute_if_absent(adapter.to_s) { ActiveJob::QueueAdapters.lookup(adapter).new }
  end

  # options: user_id (who exports), current_user_id (who is signed in: the
  # same, or the site admin simulating them), visitor (a visitor's session
  # key), model, action (serialize: ids; serialize_all: all, under nesting
  # { parent:, parent_id:, association: }), locale. Authorized again when it
  # runs, as things are now; the records themselves as the export reads them
  # (their "serialize").
  def perform(token, options)
    options = options.stringify_keys
    exports = VueScaffold::Serialization::Exports
    model = options['model'].to_s.safe_constantize
    return exports.delete(token) unless model
    visitor = options['visitor'].presence
    if visitor
      user = current_user = nil
      recipient = visitor
    else
      current_user = VueScaffold::User.unscoped.find_by(id: options['current_user_id'])
      user = options['user_id'] == options['current_user_id'] ? current_user : VueScaffold::User.unscoped.find_by(id: options['user_id'])
      return exports.delete(token) unless user && current_user
      current_user.simulated_user = user unless user == current_user
      recipient = current_user
    end
    meta = exports.meta(token)
    return unless meta # (gone: swept, or done by an earlier run)
    I18n.with_locale(options['locale'].presence || I18n.default_locale) do
      @label = VueScaffold.human_model_name(model, count: 2) # (what's exported, beside its progress)
      parent, association = nesting(options['nesting'])
      unless allowed?(current_user, user, model, options['action'].to_s, parent, association, options['nesting'])
        exports.delete(token)
        return notify(recipient, token, 'done', ok: false, message: failure(I18n.t('serialization.export_refused')))
      end
      scope = if options['all']
                parent ? parent.public_send(association.name).unscope(:order) : model.unscoped
              else
                model.unscoped.where(id: Array(options['ids']))
              end
      last = 0
      progress = lambda do |records|
        next if Time.now.to_f - last < PROGRESS_INTERVAL
        last = Time.now.to_f
        notify(recipient, token, 'running', records: records)
      end
      records = 0
      VueScaffold::RequestContext.with_request_data(ip: '', session: {}, user: current_user) do
        File.open(exports.part_path(token), 'wb') do |file|
          exporter = VueScaffold::Serialization::Exporter.new(user, progress: ->(count) { records = count; progress.(count) })
          exporter.each_line(model, scope) { |line| file.write(line) }
        end
      end
      exports.ready!(token)
      url = "#{model.vs_collection_path('serialize_download')}?_export_=#{token}"
      notify(recipient, token, 'done', ok: true, records: records, url: url, filename: meta['filename'], message: success(url, meta['filename'], records))
    end
  rescue VueScaffold::Serialization::Error => e
    VueScaffold::Serialization::Exports.delete(token)
    notify(recipient, token, 'done', ok: false, message: failure(e.message)) if recipient
  rescue StandardError => e
    VueScaffold::Serialization::Exports.delete(token)
    notify(recipient, token, 'done', ok: false, message: failure(e.message)) if recipient
    raise
  end

  private

  # What the request checked, as things are now: the person signed in
  # (enabled; a simulation still allowed), the export's permission on the
  # model, and the parent row of a nested export.
  def allowed?(current_user, user, model, action, parent, association, nesting)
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
    check = action == 'serialize_all' ? :serialize_all_authorized_for? : :serialize_authorized_for?
    return false unless model.respond_to?(check) && model.public_send(check, user, nil, options)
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

  # to every browser of the person, and kept for the ones that connect later
  # (Serialization::Pending.statuses, kind export: until it's downloaded or seen)
  def notify(recipient, token, state, **data)
    data = { label: @label }.compact.merge(data)
    VueScaffold::Serialization::Pending.write_status(token, recipient, { kind: 'export', state: state }.merge(data))
    message = { type: 'export', id: token, state: state }.merge(data)
    if recipient.is_a?(String) # a visitor's session
      ActionCable.server.broadcast(VueScaffold::Live.visitor_stream(recipient), message)
    else
      VueScaffold::ScaffoldChannel.broadcast_to(recipient, message)
    end
  rescue StandardError => e
    VueScaffold.debug("export signal failed: #{e.message}")
  end

  # (for a browser that didn't ask for it: the link; the one that did downloads at once)
  def success(url, filename, records)
    { 'css_class' => 'is-success', 'label' => I18n.t('serialization.export_ready'),
      'text' => %(<p>#{ERB::Util.h(I18n.t('serialization.export_ready_text', records: records))}</p><p><a href="#{ERB::Util.h(url)}" download>#{ERB::Util.h(filename)}</a></p>) }
  end

  def failure(error)
    { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.export_failure'), 'text' => "<p>#{ERB::Util.h(error)}</p>" }
  end
end
