# Applies a large Upload CSV (Handler::CsvUpload, over INLINE_ROWS rows) in
# the background: the same handler action the request runs, as the person
# who uploaded it (their request context: the write guard checks every row
# as theirs), the file read again from scratch and every row checked as at
# its preview. Progress and the result go to that person's socket as an
# import's do (ScaffoldChannel: { type: 'import', id:, state:, ... }), so the
# screens show them the same way.
#
# On config.import_queue_adapter, as imports.
class VueScaffold::CsvUploadJob < ActiveJob::Base
  queue_as :default

  PROGRESS_INTERVAL = 1.0

  def self.queue_adapter = VueScaffold::ImportJob.queue_adapter

  # options: user_id, current_user_id (the site admin simulating them, or
  # the same), model, locale, ip, time_zone, params (the apply
  # request's: _upload_, _hash_, _versions_, _nesting_, _apply_)
  def perform(token, options)
    options = options.stringify_keys
    model = options['model'].to_s.safe_constantize
    return unless model
    current_user = VueScaffold::User.unscoped.find_by(id: options['current_user_id'])
    user = options['user_id'] == options['current_user_id'] ? current_user : VueScaffold::User.unscoped.find_by(id: options['user_id'])
    return unless user && current_user
    recipient = current_user
    # as things are now: the person still enabled, a simulation still allowed
    return notify(recipient, token, 'done', ok: false, message: failure(I18n.t('serialization.import_refused'))) unless current_user.enabled && (user == current_user ? user.enabled : VueScaffold::User.simulation_target(current_user, user.id) == user)
    current_user.simulated_user = user unless user == current_user
    I18n.with_locale(options['locale'].presence || I18n.default_locale) do
      @label = VueScaffold.human_model_name(model, count: 2)
      unless VueScaffold::Serialization::Pending.find(token, user: user, model: model)
        return notify(recipient, token, 'done', ok: false, message: failure(I18n.t('serialization.upload_gone')))
      end
      last = 0
      progress = lambda do |done, total|
        next if Time.now.to_f - last < PROGRESS_INTERVAL
        last = Time.now.to_f
        notify(recipient, token, 'running', percent: total.positive? ? (done * 100 / total) : 0, records: done)
      end
      result = VueScaffold::RequestContext.with_request_data(ip: options['ip'].to_s, session: {}, user: current_user, time_zone: options['time_zone']) do
        VueScaffold::Audit.set(operator: nil, user_id: current_user&.id, user_login: current_user&.login, ip_address: options['ip'].to_s)
        params = ActionController::Parameters.new(options['params'].to_h.merge('_upload_' => token))
        handler = VueScaffold::Handler.new(model: model, action: 'upload_csv', params: params, session: {},
                                           path: model.vs_collection_path('upload_csv'), verb: 'POST', user: user, current_user: current_user)
        handler.csv_upload_in_job = true
        handler.csv_upload_progress = progress
        handler.prepare || handler.perform('upload_csv')
      end
      body = result.json.is_a?(Hash) ? result.json : {}
      ok = body.dig('_csv_upload_', 'applied') == true
      message = body['_message_'] || failure(I18n.t('scaffold.csv_upload.not_applied'))
      notify(recipient, token, 'done', ok: ok, model: model.name, message: message)
    end
  rescue StandardError => e
    notify(recipient, token, 'done', ok: false, message: failure(e.message)) if recipient
    raise
  end

  private

  def notify(recipient, token, state, **data)
    data = { label: @label }.compact.merge(data)
    VueScaffold::Serialization::Pending.write_status(token, recipient, { state: state }.merge(data))
    message = { type: 'import', id: token, state: state }.merge(data)
    VueScaffold::ScaffoldChannel.broadcast_to(recipient, message)
  rescue StandardError => e
    VueScaffold.debug("csv upload signal failed: #{e.message}")
  end

  def failure(text) = { 'css_class' => 'is-danger', 'label' => I18n.t('scaffold.csv_upload.not_applied'), 'text' => "<p>#{ERB::Util.h(text)}</p>" }
end
