require 'test_helper'

# The HTTP API for file columns (VueScaffold::AttachmentsController), for an
# app's own pages and programs: upload, download and remove a record's file
# at <record path>/attachment?column=..., signed in by the session or an API
# token, with the record's and the column's permissions (Project#brief: on
# no screen of the gem's).
class AttachmentApiTest < ScaffoldTestCase
  PDF = "%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n".b
  PNG = Base64.decode64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==').b

  def project = data[:project]
  def path(record = project) = VueScaffold::Attachments.url(record, :brief)
  def last_update = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: project.id, event: 'updated').order(:created_at).last
  def pdf(name = 'brief.pdf') = Rack::Test::UploadedFile.new(StringIO.new(PDF), 'application/pdf', original_filename: name)

  test 'uploads a file (multipart), downloads it, removes it: with the session' do
    sign_in(data.admin)
    post path, params: { file: pdf }
    assert_response :ok
    assert_equal({ 'column' => 'brief', 'file' => { 'filename' => 'brief.pdf', 'content_type' => 'application/pdf', 'size' => PDF.bytesize, 'url' => path },
                   'lock_version' => project.reload.lock_version }, response.parsed_body)
    assert_equal PDF, project.brief
    assert_equal 'brief.pdf', project.__vs_data__.dig('files', 'brief', 'filename')
    assert_equal PDF.bytesize, Base64.strict_decode64(last_update.data.dig('attributes', 'brief')).bytesize # audited like an edit
    get path
    assert_equal [ PDF, 'application/pdf' ], [ response.body.b, response.media_type ]
    delete path
    assert_response :ok
    assert_nil response.parsed_body['file']
    assert_nil project.reload.brief
  end

  test 'takes base64 JSON as the socket does, and PUT like POST' do
    sign_in(data.admin)
    put path, params: { file: { filename: 'dot.png', data: Base64.strict_encode64(PNG) } }, as: :json
    assert_response :ok
    assert_equal [ PNG, 'image/png' ], [ project.reload.brief, response.parsed_body.dig('file', 'content_type') ]
  end

  test "the record's and the column's permissions: read to download, update to change" do
    VueScaffold::Attachments.assign(project, :brief, { 'filename' => 'brief.pdf', 'bytes' => PDF })
    project.save!
    sign_in(data.member) # reads Apollo; updates only what is below it
    get path
    assert_response :ok
    post path, params: { file: pdf('other.pdf') }
    assert_response :forbidden
    delete path
    assert_response :forbidden
    assert_equal PDF, project.reload.brief
    get path(data[:other_project]) # Gemini: not the member's
    assert_response :forbidden
    reset!
    post path, params: { file: pdf } # signed out
    assert_not_equal 200, response.status
  end

  test 'an API token signs a program in, without a session' do
    data.admin.update_columns(tokens: { 'api' => 'k' * 50 })
    post path, params: { file: pdf }, headers: { 'Token-Login' => 'admin', 'Token-Key' => 'k' * 50, 'Token-Operator' => 'uploader' }
    assert_response :ok
    assert_equal PDF, project.reload.brief
    assert_equal [ 'admin (uploader)', path.split('?').first ], [ last_update.operator, last_update.api ]
    get path, headers: { 'Token-Login' => 'admin', 'Token-Key' => 'k' * 50 }
    assert_equal PDF, response.body.b
    post path, params: { file: pdf }, headers: { 'Token-Login' => 'admin', 'Token-Key' => 'wrong' * 10 }
    assert_response :forbidden
  end

  test 'refuses an upload without a file, and a change to a record changed since (lock_version)' do
    sign_in(data.admin)
    post path, params: {}
    assert_equal [ 406, { 'brief' => [ 'No file was sent' ] } ], [ response.status, response.parsed_body['errors'] ]
    post path, params: { file: pdf, lock_version: project.lock_version + 1 }
    assert_response :conflict
    assert_equal [ project.lock_version, [ 'The record was changed in the meantime; reload it and try again' ] ], response.parsed_body.values_at('lock_version', 'errors').then { |v, e| [ v, e['brief'] ] }
    get "#{project.class.vs_member_path('attachment', id: project.id)}?column=name"
    assert_response :not_found
    get "#{project.class.vs_member_path('attachment', id: project.id)}?column=api_key" # not a file (and a secret)
    assert_response :not_found
  end

  test 'a plain HTML form: _method=delete, and redirect_to a page of the site (flash[:alert] when refused)' do
    sign_in(data.admin)
    post path, params: { file: pdf, redirect_to: '/en/my/page' }
    assert_redirected_to '/en/my/page'
    assert_equal 303, response.status
    post path, params: { _method: 'delete', redirect_to: '/en/my/page' }
    assert_redirected_to '/en/my/page'
    assert_nil project.reload.brief
    post path, params: { redirect_to: '/en/my/page' }
    assert_equal 'No file was sent', flash[:alert]
    post path, params: { file: pdf, redirect_to: 'https://evil.example/' } # not a path of the site: JSON
    assert_equal 200, response.status
    assert_equal 'brief', response.parsed_body['column']
  end

  test 'a public link: a visitor downloads it, with no session and no permission' do
    VueScaffold::Attachments.assign(project, :brief, { 'filename' => 'brief.pdf', 'bytes' => PDF })
    project.save!
    get path
    assert_response :unauthorized # the plain link: signed-in users with read permission only
    link = ActionView::Base.empty.vs_attachment(project, :brief, public: true)['url']
    assert_match(/&token=/, link)
    get link
    assert_response :ok
    assert_equal [ PDF, 'application/pdf' ], [ response.body.b, response.media_type ]
    assert_match(/\Aattachment; filename="brief.pdf"/, response.headers['Content-Disposition'])
    assert_match(/sandbox/, response.headers['Content-Security-Policy'])
  end

  test 'a public link is for its own record and column; altered, expired or for changes it gives nothing' do
    other = data[:other_project]
    [ project, other ].each { |p| VueScaffold::Attachments.assign(p, :brief, { 'filename' => "#{p.name}.pdf", 'bytes' => PDF }); p.save! }
    token = VueScaffold::Attachments.public_token(project, :brief)
    get "#{path(other)}&token=#{token}" # Apollo's token on Gemini
    assert_response :unauthorized
    get "#{project.class.vs_member_path('attachment', id: project.id)}?column=name&token=#{token}" # another column
    assert_response :not_found
    get "#{path}&token=#{token}x" # altered
    assert_response :unauthorized
    expiring = VueScaffold::Attachments.url(project, :brief, public: true, expires_in: 1.hour)
    get expiring
    assert_response :ok
    travel 2.hours do
      get expiring
      assert_response :unauthorized
    end
    post VueScaffold::Attachments.url(project, :brief, public: true), params: { file: pdf('other.pdf') } # only downloads
    assert_not_equal 200, response.status
    assert_equal 'Apollo.pdf', project.reload.__vs_data__.dig('files', 'brief', 'filename')
  end

  test 'resetting the link secret ends every public link given out; a new file keeps them working, removing it ends them' do
    sign_in(data.admin)
    post path, params: { file: pdf('one.pdf') }
    old_link = VueScaffold::Attachments.url(project.reload, :brief, public: true)
    reset!
    get old_link
    assert_response :ok
    sign_in(data.admin)
    post path, params: { file: Rack::Test::UploadedFile.new(StringIO.new(PNG), 'image/png', original_filename: 'two.png') }
    reset!
    get old_link
    assert_equal PNG, response.body.b # the column's file of the moment
    VueScaffold::Attachments.reset_public_links(project.reload, :brief)
    get old_link
    assert_response :unauthorized
    new_link = VueScaffold::Attachments.url(project.reload, :brief, public: true)
    get new_link
    assert_response :ok
    sign_in(data.admin)
    delete path
    post path, params: { file: pdf('three.pdf') } # a new file after none: its secret is made for its next public link
    reset!
    get new_link
    assert_response :unauthorized
  end

  test 'a link secret is made when a public link is first asked for, saved alone (nothing else in __vs_data__, no edit)' do
    project.update_columns(brief: PDF, __vs_data__: { 'created_by' => 'someone' }) # written without its entry
    lock_version = project.reload.lock_version
    link = ActionView::Base.empty.vs_attachment_url(project, :brief, public: true)
    secret = project.reload.__vs_data__.dig('files', 'brief', 'link_secret')
    assert secret.present?
    assert_equal [ 'someone', lock_version ], [ project.__vs_data__['created_by'], project.lock_version ]
    assert_equal secret, VueScaffold::Attachments.link_secret(project, :brief) # the same one from then on
    get link
    assert_equal PDF, response.body.b
    project.update_columns(__vs_data__: { 'files' => { 'brief' => { 'filename' => 'x.pdf' } } }) # the secret removed by hand: links end
    get link
    assert_response :unauthorized
    assert_nil VueScaffold::Attachments.url(Project.new, :brief, public: true) # no record, no file: no public link
  end

  test "a model with no rules (site admins only) keeps its files to site admins" do
    vault = Vault.create!(name: 'Keys')
    VueScaffold::Attachments.assign(vault, :document, { 'filename' => 'keys.pdf', 'bytes' => PDF })
    vault.save!
    url = VueScaffold::Attachments.url(vault, :document)
    get url
    assert_not_equal 200, response.status # a visitor
    post url, params: { file: pdf('mine.pdf') }
    assert_not_equal 200, response.status
    sign_in(data.member)
    get url
    assert_response :forbidden
    delete url
    assert_response :forbidden
    assert_equal PDF, vault.reload.document
    as(data.admin)
    get url
    assert_equal PDF, response.body.b
  end

  test 'a file column on no screen is served only when declared (options http: true); column rules apply' do
    sign_in(data.admin)
    post path, params: { file: pdf } # Project#brief: http: true
    assert_response :ok
    Project.singleton_class.alias_method(:vs_original_config, :vs_config)
    plain = Project.vs_config.deep_stringify_keys.tap { |c| c['columns'].delete('brief') }
    Project.define_singleton_method(:vs_config) { plain }
    VueScaffold::Model.clear_configs
    get path
    assert_response :not_found # not on a screen, not declared: not reachable
    post path, params: { file: pdf }
    assert_response :not_found
  ensure
    Project.singleton_class.alias_method(:vs_config, :vs_original_config) if Project.singleton_class.method_defined?(:vs_original_config)
    VueScaffold::Model.clear_configs
  end

  test "the model's column rules apply to files too" do
    sign_in(data.admin)
    VueScaffold::Attachments.assign(project, :brief, { 'filename' => 'brief.pdf', 'bytes' => PDF })
    project.save!
    Project.define_singleton_method(:authorized_column_for?) { |_user, _permission, column| column.to_s != 'brief' }
    get path
    assert_response :forbidden
    post path, params: { file: pdf('other.pdf') }
    assert_response :forbidden
  ensure
    Project.singleton_class.remove_method(:authorized_column_for?) if Project.singleton_class.method_defined?(:authorized_column_for?, false)
  end

  test 'an upload larger than the column takes is refused before it is read (413), and before it is decoded' do
    sign_in(data.admin)
    limit = VueScaffold::Attachments.request_limit(Project, 'brief')
    post path, params: { file: pdf }, headers: { 'CONTENT_LENGTH' => (limit + 1).to_s }
    assert_equal 413, response.status
    assert_match(/The file is too large/, response.parsed_body.dig('errors', 'brief', 0))
    huge = { 'filename' => 'big.pdf', 'data' => 'A' * ((10.megabytes * 4 / 3) + 1000) }
    assert_equal :too_large, VueScaffold::Attachments.upload(huge, max: 10.megabytes) # by its length
    big_file = Rack::Test::UploadedFile.new(StringIO.new('x' * 2048), 'application/pdf', original_filename: 'big.pdf')
    assert_equal :too_large, VueScaffold::Attachments.upload(big_file, max: 1024) # by its size, unread
  end

  # the database path (no disk cache)
  def without_file_cache
    saved = VueScaffold.config.attachment_cache_path
    VueScaffold.config.attachment_cache_path = nil
    yield
  ensure
    VueScaffold.config.attachment_cache_path = saved
  end

  test 'a large file streams in pieces, each read alone; a compressed one comes whole' do
    without_file_cache { large_file_streams }
  end

  def large_file_streams
    sign_in(data.admin)
    big = SecureRandom.random_bytes(3 * 1024 * 1024 + 123) # random: PostgreSQL keeps it uncompressed
    VueScaffold::Attachments.assign(project, :brief, { 'filename' => 'big.bin', 'bytes' => big })
    project.save!
    pieces = 0
    counter = ->(*, payload) { pieces += 1 if payload[:sql].to_s.include?('substring(') }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { get path }
    assert_response :ok
    assert_equal [ big.bytesize.to_s, big ], [ response.headers['Content-Length'], response.body.b ]
    assert_operator pieces, :>=, 4 # a first look at its type, then 1 MB pieces
    plain = 'a' * (3 * 1024 * 1024) # compressible: kept compressed, read whole
    VueScaffold::Attachments.assign(project, :brief, { 'filename' => 'plain.txt', 'bytes' => plain })
    project.save!
    file = VueScaffold::Attachments.download(VueScaffold::Attachments.find_without_files(Project, project.id), 'brief')
    assert_equal [ plain, nil ], [ file['data'], file['chunks'] ]
  end

  test 'a file changed while it streams stops short, never a mix of two' do
    without_file_cache { changed_while_streaming }
  end

  def changed_while_streaming
    big = SecureRandom.random_bytes(3 * 1024 * 1024)
    VueScaffold::Attachments.assign(project, :brief, { 'filename' => 'big.bin', 'bytes' => big })
    project.save!
    chunks = VueScaffold::Attachments.download(VueScaffold::Attachments.find_without_files(Project, project.id), 'brief')['chunks']
    first = chunks.next
    assert_equal big.byteslice(0, first.bytesize), first
    project.reload.update!(name: 'Changed') # (lock_version moves on)
    assert_raises(StopIteration) { chunks.next }
  end

  test 'the audit trail keeps no public link secrets' do
    sign_in(data.admin)
    post path, params: { file: pdf }
    VueScaffold::Attachments.url(project.reload, :brief, public: true)
    project.update!(name: 'Apollo II')
    entry = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: project.id, event: 'updated').order(:created_at).last
    assert_equal 'brief.pdf', entry.data.dig('attributes', '__vs_data__', 'files', 'brief', 'filename')
    assert_nil entry.data.dig('attributes', '__vs_data__', 'files', 'brief', 'link_secret')
  end

  test "Ruby helpers for the app's own code and views" do
    VueScaffold::Attachments.assign(project, :brief, pdf('plan.pdf')) # an uploaded file as it comes in params
    project.save!
    assert_equal({ 'filename' => 'plan.pdf', 'content_type' => 'application/pdf', 'size' => PDF.bytesize, 'data' => PDF }, VueScaffold::Attachments.read(project.reload, :brief))
    view = ActionView::Base.empty
    assert_equal "/en/projects/#{project.id}/attachment?column=brief&inline=1", view.vs_attachment_url(project, :brief, inline: true)
    assert_equal 'plan.pdf', view.vs_attachment(project, :brief)['filename']
  end
end
