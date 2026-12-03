# Downloads of file columns (VueScaffold::Attachments), over HTTP since they
# move files:
#
#   GET /projects/:id/attachment?column=contract            a download
#   GET /projects/:id/attachment?column=photo&inline=1      an image, shown in the page
#
# The command runs through VueScaffold::Handler like a socket command (the
# session's user, or a visitor on a public model): the record's read
# permission and the column's are checked there. Only common image types
# are ever served inline; the rest are downloads, sandboxed, so a file never
# runs as a page of the site.
class VueScaffold::AttachmentsController < VueScaffold.config.parent_controller.constantize
  include VueScaffold::Authentication

  def show
    target = VueScaffold::Paths.resolve(request.path, 'GET')
    return head(:not_found) unless target&.action == 'attachment'
    user = current_user.try(:simulated_user) || current_user
    params[:id] = target.id
    handler = VueScaffold::Handler.new(model: target.model, action: 'attachment', params: params, session: session, path: request.path,
                                       verb: 'GET', user: user, current_user: current_user)
    result = handler.prepare || handler.perform('attachment')
    file = result.json.is_a?(Hash) && result.json['_attachment_']
    return head(result.status == 200 ? :not_found : result.status) unless file
    inline = params[:inline].present? && VueScaffold::Attachments::INLINE_TYPES.include?(file['content_type'])
    response.headers['Content-Security-Policy'] = "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; sandbox"
    response.headers['Cache-Control'] = 'private, no-store'
    send_data file['data'], filename: file['filename'], type: inline ? file['content_type'] : (file['content_type'].presence || 'application/octet-stream'),
                            disposition: inline ? 'inline' : 'attachment'
  end
end
