require 'test_helper'

# File columns (VueScaffold::Attachments): a bytea column (Gadget#contract)
# and a text column holding base64 (Gadget#photo), their names, types and
# sizes in __vs_data__. Forms send files over the socket; downloads are HTTP.
class FileColumnsTest < ScaffoldTestCase
  PNG = Base64.decode64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==').b
  PDF = "%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n".b

  setup { sign_in(data.admin) }

  def file(name, bytes, type = nil) = { 'filename' => name, 'content_type' => type, 'data' => Base64.strict_encode64(bytes) }
  def create(attrs) = scaffold(:post, '/en/gadgets', { name: 'Widget' }.merge(attrs))
  def update(gadget, attrs) = scaffold(:put, "/en/gadgets/#{gadget.id}", attrs.merge(lock_version: gadget.reload.lock_version))
  def row(gadget) = items(scaffold(:get, '/en/gadgets')).find { |i| i['id'] == gadget.id }
  def meta(gadget, col) = gadget.reload.__vs_data__.dig('files', col)&.except('link_secret')
  def entries(record) = record.__vs_data__['files'].transform_values { |e| e.except('link_secret') } # (each has its public links' secret too)
  def form(gadget) = scaffold(:get, "/en/gadgets/#{gadget.id}/edit").body.dig('_panel_', 'components').to_h { |c| [ c['column'], c ] }

  test 'a bytea column is a file; a text column declared form_ui :file keeps it in base64' do
    columns = Gadget.vs_normalized_config['columns']
    assert_equal [ 'file', 'file' ], columns['contract'].values_at('form_ui', 'ui').map(&:to_s)
    assert_equal({ 'storage' => 'binary', 'max_size' => 1.megabyte, 'accept' => '.pdf,image/*' }, columns['contract']['options'].slice('storage', 'max_size', 'accept'))
    assert_equal [ 'base64', 10.megabytes ], columns['photo']['options'].values_at('storage', 'max_size')
    assert_equal 'file', columns['contract']['search_ui'].to_s # has a file, or none (TypedSearchTest)
    assert_not_includes Gadget.vs_normalized_config.dig('search', 'text').map(&:to_s), 'photo' # never as text
    assert_not columns['photo']['sortable']
  end

  test 'saves an upload with its name, type and size in __vs_data__; lists read them from there' do
    assert_equal 201, create(contract: file('terms.pdf', PDF), photo: file('me.png', PNG, 'image/png')).status
    gadget = Gadget.last
    assert_equal PDF, gadget.contract
    assert_equal Base64.strict_encode64(PNG), gadget.photo
    assert_equal({ 'contract' => { 'filename' => 'terms.pdf', 'content_type' => 'application/pdf', 'size' => PDF.bytesize, 'sha256' => Digest::SHA256.hexdigest(PDF) },
                   'photo' => { 'filename' => 'me.png', 'content_type' => 'image/png', 'size' => PNG.bytesize, 'sha256' => Digest::SHA256.hexdigest(PNG) } }, entries(gadget))
    assert_nil gadget.__vs_data__.dig('files', 'contract', 'link_secret') # made only for a public link
    VueScaffold::Attachments.url(gadget, :contract, public: true)
    assert_equal 22, gadget.reload.__vs_data__.dig('files', 'contract', 'link_secret').length # random, then kept
    assert_equal 'admin', gadget.__vs_data__['created_by'] # beside the audit trail's own
    cell = row(gadget)['contract']['value']
    assert_equal({ 'filename' => 'terms.pdf', 'content_type' => 'application/pdf', 'size' => PDF.bytesize, 'url' => "/en/gadgets/#{gadget.id}/attachment?column=contract" }, cell)
    assert_equal [ 'me.png', 'image/png', PNG.bytesize ], row(gadget)['photo']['value'].values_at('filename', 'content_type', 'size') # exact (not estimated from the base64)
  end

  test 'a file written without its entry: a name from the label, its type from its bytes, its size from the database' do
    create({})
    gadget = Gadget.last
    Gadget.where(id: gadget.id).update_all(photo: Base64.strict_encode64(PNG)) # (the app's own code, not keeping __vs_data__ in step)
    photo = row(gadget)['photo']['value']
    assert_equal [ 'widget-photo', nil ], photo.values_at('filename', 'content_type') # the list does not read the file
    assert_in_delta PNG.bytesize, photo['size'], 2 # estimated from the base64's length
    assert_equal [ 'widget-photo.png', 'image/png', PNG.bytesize ], form(gadget)['photo']['value'].values_at('filename', 'content_type', 'size')
    get "/en/gadgets/#{gadget.id}/attachment?column=photo"
    assert_equal [ PNG, 'image/png' ], [ response.body.b, response.media_type ]
  end

  test 'downloads over HTTP; only images inline, and the socket refuses it' do
    create(contract: file('terms.pdf', PDF), photo: file('me.png', PNG))
    gadget = Gadget.last
    get "/en/gadgets/#{gadget.id}/attachment?column=contract"
    assert_response :ok
    assert_equal PDF, response.body.b
    assert_match(/attachment; filename="terms.pdf"/, response.headers['Content-Disposition'])
    assert_match(/sandbox/, response.headers['Content-Security-Policy'])
    get "/en/gadgets/#{gadget.id}/attachment?column=contract&inline=1"
    assert_match(/\Aattachment/, response.headers['Content-Disposition']) # a PDF is never shown in the page
    get "/en/gadgets/#{gadget.id}/attachment?column=photo&inline=1"
    assert_equal [ 'image/png', PNG ], [ response.media_type, response.body.b ]
    assert_match(/\Ainline/, response.headers['Content-Disposition'])
    get "/en/gadgets/#{gadget.id}/attachment?column=name"
    assert_response :not_found
    assert_equal 405, scaffold(:get, "/en/gadgets/#{gadget.id}/attachment", { column: 'contract' }).status
  end

  test 'the form gets the file described, never its content; sending that back keeps it, null removes it' do
    create(contract: file('terms.pdf', PDF))
    gadget = Gadget.last
    field = form(gadget)['contract']
    assert_equal [ 'file', 'terms.pdf' ], [ field['ui'], field['value']['filename'] ]
    assert_not field['value'].key?('data')
    assert_equal 200, update(gadget, contract: field['value'], name: 'Renamed').status
    assert_equal [ PDF, 'Renamed' ], [ gadget.reload.contract, gadget.name ]
    assert_equal 200, update(gadget, contract: file('scan.png', PNG)).status
    assert_equal PNG, gadget.reload.contract
    assert_equal({ 'filename' => 'scan.png', 'content_type' => 'image/png', 'size' => PNG.bytesize, 'sha256' => Digest::SHA256.hexdigest(PNG) }, meta(gadget, 'contract'))
    result = update(gadget, contract: nil)
    assert_equal 200, result.status
    assert_nil result.body.dig('item', 'contract', 'value')
    assert_nil gadget.reload.contract
    assert_nil gadget.__vs_data__['files'] # its entry gone (the last one: no files key)
  end

  test 'a model that is not audited gets __vs_data__ for its files' do
    Badge.connection.execute('ALTER TABLE badges DROP COLUMN IF EXISTS __vs_data__') # as a new table has it
    Badge.reset_column_information
    VueScaffold::Model.clear_configs
    assert_not Badge.columns_hash.key?('__vs_data__')
    assert_equal 201, scaffold(:post, '/en/badges', { name: 'Gold', image: file('gold.png', PNG) }).status
    badge = Badge.last
    assert_equal [ PNG, 'gold.png' ], [ badge.image, badge.__vs_data__.dig('files', 'image', 'filename') ]
    assert_equal [ 'files' ], badge.__vs_data__.keys # nothing else: not audited
    assert_equal({ 'image' => { 'filename' => 'gold.png', 'content_type' => 'image/png', 'size' => PNG.bytesize, 'sha256' => Digest::SHA256.hexdigest(PNG) } }, entries(badge))
  end

  test 'refuses a file too large, of a kind not taken, or not whole' do
    create({})
    gadget = Gadget.last
    big = update(gadget, contract: file('big.pdf', PDF + ('x' * 1.megabyte)))
    assert_equal [ 406, [ 'The file is too large (at most 1 MB)' ] ], [ big.status, big.body.dig('errors', 'contract') ]
    text = update(gadget, contract: file('notes.txt', 'plain text'))
    assert_equal [ 'Not a file of the kind it takes (.pdf, image/*)' ], text.body.dig('errors', 'contract')
    assert_equal [ 'Not a file of the kind it takes (image/*)' ], update(gadget, photo: file('terms.pdf', PDF)).body.dig('errors', 'photo')
    assert_equal [ 'The file did not arrive whole; choose it again' ], update(gadget, contract: { 'filename' => 'x.pdf', 'data' => '%%%' }).body.dig('errors', 'contract')
    assert_nil gadget.reload.contract
  end

  test 'the audit trail keeps bytea in base64; the recycle bin brings a deleted file back' do
    create(contract: file('terms.pdf', PDF), photo: file('me.png', PNG))
    gadget = Gadget.last
    created = VueScaffold::Audit.where(item_type: 'Gadget', item_id: gadget.id, event: 'created').last
    assert_equal [ Base64.strict_encode64(PDF), Base64.strict_encode64(PNG) ], created.data['attributes'].values_at('contract', 'photo') # (a text column holds base64 already)
    update(gadget, contract: file('scan.png', PNG))
    changes = VueScaffold::Audit.where(item_type: 'Gadget', item_id: gadget.id, event: 'updated').last.data['changes']['contract']
    assert_equal [ PDF, PNG ], changes.map { |c| Base64.strict_decode64(c) }
    assert_equal 200, scaffold(:delete, "/en/gadgets/#{gadget.id}", { lock_version: gadget.reload.lock_version }).status
    deleted = VueScaffold::Audit.where(item_type: 'Gadget', item_id: gadget.id, event: 'deleted').last
    listed = items(scaffold(:get, '/en/gadgets/recycle_list')).find { |i| i['id'] == deleted.id }
    assert_equal [ 'scan.png', PNG.bytesize ], listed['contract']['value'].values_at('filename', 'size')
    assert_equal 200, scaffold(:put, "/en/gadgets/#{deleted.id}/recycle_recover").status
    back = Gadget.find(gadget.id)
    assert_equal [ PNG, Base64.strict_encode64(PNG), 'scan.png' ], [ back.contract, back.photo, meta(back, 'contract')['filename'] ]
  end

  test 'restoring a version brings its file back with its name and type; the preview shows them' do
    create(contract: file('terms.pdf', PDF))
    gadget = Gadget.last
    update(gadget, contract: file('scan.png', PNG))
    created = VueScaffold::Audit.where(item_type: 'Gadget', item_id: gadget.id, event: 'created').last
    nesting = { _nesting_: { parent: 'Gadget', parent_id: gadget.id, association: 'audits' } }
    preview = scaffold(:put, "/en/audits/#{created.id}/restore", nesting.merge(_preview_: true))
    assert_equal 200, preview.status
    text = preview.body.dig('_preview_', 'text')
    assert_includes text, "scan.png (#{PNG.bytesize} Bytes)"
    assert_includes text, "terms.pdf (#{PDF.bytesize} Bytes)"
    assert_equal 200, scaffold(:put, "/en/audits/#{created.id}/restore", nesting).status
    assert_equal PDF, gadget.reload.contract
    assert_equal [ 'terms.pdf', 'application/pdf', 'admin' ], [ *meta(gadget, 'contract').values_at('filename', 'content_type'), gadget.__vs_data__['updated_by'] ]
  end

  test 'a restore or an import never brings back a public link secret that was reset' do
    create(name: 'Linked', contract: file('terms.pdf', PDF))
    gadget = Gadget.last
    link = VueScaffold::Attachments.url(gadget, :contract, public: true)
    created = VueScaffold::Audit.where(item_type: 'Gadget', item_id: gadget.id, event: 'created').last
    VueScaffold::Attachments.reset_public_links(gadget, :contract)
    update(gadget, contract: file('scan.png', PNG))
    nesting = { _nesting_: { parent: 'Gadget', parent_id: gadget.id, association: 'audits' } }
    assert_equal 200, scaffold(:put, "/en/audits/#{created.id}/restore", nesting).status
    assert_equal [ PDF, 'terms.pdf' ], [ gadget.reload.contract, meta(gadget, 'contract')['filename'] ]
    old_secret = VueScaffold::Attachments.public_target(link[/token=([^&]+)/, 1]).last
    assert_not VueScaffold::Attachments.link_secret_valid?(gadget, 'contract', old_secret) # (Gadget is public: its plain link serves anyone anyway)
    document = unseal(Gadget.serialization_export(user: data.admin, scope: Gadget.where(id: gadget.id))).to_json
    assert_not_includes document, 'link_secret'
  end

  test 'a column may take less than the global limit, never more' do
    previous = VueScaffold.config.attachment_max_size
    VueScaffold.config.attachment_max_size = 512.kilobytes
    VueScaffold::Model.clear_configs
    assert_equal [ 512.kilobytes, 512.kilobytes ], %w[contract photo].map { |c| Gadget.vs_normalized_config.dig('columns', c, 'options', 'max_size') } # contract asks for 1 MB
    VueScaffold.config.attachment_max_size = 20.megabytes
    VueScaffold::Model.clear_configs
    assert_equal [ 1.megabyte, 20.megabytes ], %w[contract photo].map { |c| Gadget.vs_normalized_config.dig('columns', c, 'options', 'max_size') }
  ensure
    VueScaffold.config.attachment_max_size = previous
    VueScaffold::Model.clear_configs
  end

  test "exports carry bytea in base64 and the files' entries; imports keep them, created_by is the importer's" do
    create(name: 'Exported', contract: file('terms.pdf', PDF), photo: file('me.png', PNG))
    gadget = Gadget.last
    Gadget.where(id: gadget.id).update_all(__vs_data__: gadget.__vs_data__.merge('created_by' => 'someone else'))
    document = unseal(Gadget.serialization_export(user: data.admin, scope: Gadget.where(id: gadget.id)))
    record = document['records'].first
    assert_equal Base64.strict_encode64(PDF), record['contract']
    assert_equal({ 'files' => entries(gadget.reload) }, record['__vs_data__']) # only the files' entries (no link secrets)
    gadget.destroy
    result = nil
    VueScaffold::Audit.set(operator: 'importer') { result = Gadget.serialization_import(seal(document).to_json, user: data.admin) }
    assert_empty result.errors
    back = Gadget.find_by!(name: 'Exported')
    assert_equal [ PDF, Base64.strict_encode64(PNG) ], [ back.contract, back.photo ]
    assert_equal [ 'terms.pdf', 'me.png' ], [ meta(back, 'contract')['filename'], meta(back, 'photo')['filename'] ]
    assert_equal 'importer', back.__vs_data__['created_by']
  end
end
