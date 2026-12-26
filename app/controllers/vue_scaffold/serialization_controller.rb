# Export (download) and import (upload) of Serializable models, over HTTP
# since they move files. Routed by vue_scaffold_routes for the built-in
# actions at a model's paths:
#
#   GET  /projects/:id/serialize        a row (id 0 with _batch_[]: the marked rows)
#   GET  /projects/serialize_all        the list (under _nesting_'s parent)
#        (both with _background_: queued, VueScaffold::ExportJob; its id back)
#   GET  /projects/serialize_download   an export made in the background (_export_: its id)
#   POST /projects/deserialize          import, keeping existing records
#   POST /projects/deserialize_overwrite  import, overwriting them
#   GET  /projects/download_csv         the list as a spreadsheet (list: { csv: true }),
#                                     as searched and sorted (_searching_, _sorting_, _nesting_)
#   POST /projects/upload_csv           a spreadsheet into the list (list: { csv_upload: }):
#                                     its preview (files[]), or applied (_upload_, _apply_)
#
# The command runs through VueScaffold::Handler like a socket command: the
# session's user, nesting, and the action's permission are checked there.
class VueScaffold::SerializationController < VueScaffold.config.parent_controller.constantize
  self.vs_simulation = true # (the gem's screens: a site admin's Simulate user applies)
  include VueScaffold::Authentication
  include VueScaffold::OriginCheck # (whether or not the app's base controller has it: an import changes data)
  allow_unauthenticated_access # permissions checked per model and record (public models are open)

  def perform
    target = VueScaffold::Paths.resolve(request.path, request.request_method)
    model = target&.model
    csv = (target&.action == 'download_csv' && model.respond_to?(:vs_csv_download?) && model.vs_csv_download?) ||
          (target&.action == 'upload_csv' && model.respond_to?(:vs_csv_upload?) && model.vs_csv_upload?)
    return head(:not_found) unless csv || (model.respond_to?(:vs_serializable?) && model.vs_serializable? && VueScaffold::Model::SERIALIZATION_ACTIONS.include?(target.action))
    user = current_user.try(:simulated_user) || current_user # (a visitor: nil, the Anonymous group's grants decide)
    params[:id] = target.id if target.id
    handler = VueScaffold::Handler.new(model: model, action: target.action, params: params, session: session, path: request.path,
                                       verb: request.request_method, user: user, current_user: current_user)
    result = handler.prepare || handler.perform(target.action)
    download = result.json.is_a?(Hash) && result.json['_download_']
    file = result.json.is_a?(Hash) && result.json['_file_']
    if download
      stream_download(download)
    elsif file # (an export made in the background, ready)
      headers['Cache-Control'] = 'no-cache, no-store'
      send_file file['path'], filename: file['filename'], type: 'application/octet-stream', disposition: 'attachment'
    elsif result.json
      render json: result.json, status: result.status
    else
      head result.status
    end
  end

  private

  # The export, sent as it is written (a line at a time: never whole in
  # memory). Nothing buffers it on the way: no ETag, no proxy buffering.
  def stream_download(download)
    headers['Content-Type'] = download['content_type'] || 'application/octet-stream'
    headers['Content-Disposition'] = ActionDispatch::Http::ContentDisposition.format(disposition: 'attachment', filename: download['filename'])
    headers['Cache-Control'] = 'no-cache'
    headers['X-Accel-Buffering'] = 'no'
    headers['Last-Modified'] = Time.now.httpdate
    headers.delete('Content-Length')
    self.response_body = Enumerator.new { |out| download['stream'].call(out) }
  end
end
