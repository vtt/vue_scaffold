# File columns over HTTP (VueScaffold::Attachments), at the record's path:
#
#   GET        /projects/:id/attachment?column=contract          the file, a download
#   GET        /projects/:id/attachment?column=logo&inline=1     an image, shown in the page
#   GET        /projects/:id/attachment?column=contract&token=…  a public link (Attachments.url(public: true)):
#                                                                anyone, no sign-in, no permission check
#   POST|PUT   /projects/:id/attachment?column=contract          a new file: multipart "file"
#                                                                (or JSON { file: { filename, data } }, data in base64)
#   DELETE     /projects/:id/attachment?column=contract          no file
#
# The gem's screens use it, and so can the app's own pages and programs:
# signed in by the session (from the site's own pages: VueScaffold::OriginCheck)
# or by an API token (headers Token-Login, Token-Key: VueScaffold::ApiAuthentication).
# The command runs through VueScaffold::Handler like a socket command: the
# record's permissions and the column's are checked there (read to
# download; update to change), and a change is audited and pushed to open
# screens like an edit. Changes answer JSON:
#
#   200 { column, file: { filename, content_type, size, url } | null, lock_version }
#   406 { errors: { contract: [ "The file is too large (at most 10 MB)" ] } }
#   409 { lock_version, errors }    (lock_version sent, and the record changed since)
#   403, 404
#
# A plain HTML form can send redirect_to (a path of this site): the answer
# is then a redirect there, with flash[:alert] holding the messages of a
# refused change. Only common image types are ever served inline; the rest
# are downloads, sandboxed, so a file never runs as a page of the site.
#
# Downloads come from the disk cache (config.attachment_cache_path) once a
# file is in it: authorized here, then sent by send_file, so by nginx when
# Rails is set up for X-Accel-Redirect (docs/files.md). Its SHA-256 is the
# ETag: a browser that has the file gets 304.
class VueScaffold::AttachmentsController < VueScaffold.config.parent_controller.constantize
  self.vs_simulation = true # (the gem's screens: a site admin's Simulate user applies)
  include VueScaffold::Authentication
  include VueScaffold::OriginCheck # (whether or not the app's base controller has it; a token request skips it, below)
  allow_unauthenticated_access # permissions checked per model and record (public models are open)
  include VueScaffold::ApiAuthentication::Token

  # an API token, when the request sends one (other programs: no origin to
  # check); inside the request's context (RequestContext starts it afresh),
  # so the audit trail names the token's user
  around_action :vs_authenticate_api_token, if: :vs_token_request?
  skip_origin_check(if: :vs_token_request?)
  skip_forgery_protection(if: :vs_token_request?) if respond_to?(:skip_forgery_protection)
  # an upload larger than the column takes is refused before it is read
  prepend_before_action :refuse_oversized_upload, only: :change

  def show
    file = public_file # a public link's (an invalid or expired one: as without it)
    unless file
      result = run('GET')
      file = result.json.is_a?(Hash) && result.json['_attachment_']
      return head(result.status == 200 ? :not_found : result.status) unless file
    end
    inline = params[:inline].present? && VueScaffold::Attachments::INLINE_TYPES.include?(file['content_type'])
    response.headers['Content-Security-Policy'] = "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; sandbox"
    response.headers['Cache-Control'] = 'private, no-store'
    type = inline ? file['content_type'] : (file['content_type'].presence || 'application/octet-stream')
    disposition = ActionDispatch::Http::ContentDisposition.format(disposition: inline ? 'inline' : 'attachment', filename: file['filename'])
    if file['path'] # the disk cache: its digest the ETag (the browser asks again each time: still authorized)
      etag = %("#{file['sha256']}")
      response.headers['ETag'] = etag
      response.headers.delete('Cache-Control')
      response.cache_control.replace(no_cache: true, extras: [ 'private' ]) # (Rails writes "no-cache, private")
      return head(:not_modified) if request.headers['If-None-Match'].to_s.split(/\s*,\s*/).include?(etag)
      response.headers['X-Content-Type-Options'] = 'nosniff'
      send_file file['path'], filename: file['filename'], type: type, disposition: inline ? 'inline' : 'attachment' # (X-Accel-Redirect: nginx sends it)
    elsif file['chunks'] # a large file, in pieces as they are read
      response.headers['Content-Type'] = type
      response.headers['Content-Disposition'] = disposition
      response.headers['Content-Length'] = file['size'].to_s
      response.headers['X-Content-Type-Options'] = 'nosniff'
      self.response_body = file['chunks']
    else
      send_data file['data'], filename: file['filename'], type: type, disposition: inline ? 'inline' : 'attachment'
    end
  end

  def change
    result = run(request.request_method)
    if (target = local_redirect)
      flash[:alert] = refusal_text(result) unless result.status == 200
      return redirect_to(target, status: :see_other)
    end
    result.json ? render(json: result.json, status: result.status) : head(result.status)
  end

  private

  def vs_token_request? = request.headers['Token-Login'].present?

  # 413 for a body larger than a file of the column could make, from the
  # request's declared length and the column in its query string: nothing
  # of the body is read (or parsed) first
  def refuse_oversized_upload
    return if request.request_method == 'DELETE'
    target = VueScaffold::Paths.resolve(request.path, request.request_method)
    col = request.query_parameters['column'].to_s
    return unless target&.action == 'attachment' && VueScaffold::Attachments.column?(target.model, col)
    return if request.content_length.to_i <= VueScaffold::Attachments.request_limit(target.model, col)
    size = ActiveSupport::NumberHelper.number_to_human_size(VueScaffold::Attachments.max_size(target.model, col) || VueScaffold.config.attachment_max_size)
    render json: { 'errors' => { col => [ I18n.t('scaffold.errors.files.too_large', size: size) ] } }, status: :content_too_large
  end

  # The file a public link's token gives: for the record and column it was
  # made for only, while it is a file column (and not a secret)
  def public_file
    return nil if params[:token].blank?
    model_name, id, col, secret = VueScaffold::Attachments.public_target(params[:token])
    target = VueScaffold::Paths.resolve(request.path, 'GET')
    return nil unless model_name && target&.action == 'attachment' && target.model.name == model_name && target.id.to_s == id && params[:column].to_s == col
    return nil unless VueScaffold::Attachments.column?(target.model, col) && !target.model.vs_secret_columns.include?(col)
    record = VueScaffold::Attachments.find_without_files(target.model, id)
    return nil unless record && VueScaffold::Attachments.link_secret_valid?(record, col, secret) # (reset: links given out before end)
    VueScaffold::Attachments.download(record, col)
  end

  def run(verb)
    target = VueScaffold::Paths.resolve(request.path, verb)
    return VueScaffold::Handler::Result.new(status: 404, json: nil) unless target&.action == 'attachment'
    user = current_api_user || current_user.try(:simulated_user) || current_user
    params[:id] = target.id
    handler = VueScaffold::Handler.new(model: target.model, action: 'attachment', params: params, session: session, path: request.path,
                                       verb: verb, user: user, current_user: current_api_user || current_user)
    handler.prepare || handler.perform('attachment')
  end

  # redirect_to, when it is a path of this site
  def local_redirect
    path = params[:redirect_to].to_s
    path if path.start_with?('/') && !path.start_with?('//') && !path.include?('\\')
  end

  def refusal_text(result)
    errors = result.json.is_a?(Hash) && result.json['errors']
    messages = errors.respond_to?(:values) ? errors.values.flatten : []
    messages.presence&.join(', ') || I18n.t("scaffold.errors.#{result.status}_body", default: Rack::Utils::HTTP_STATUS_CODES[result.status].to_s)
  end
end
