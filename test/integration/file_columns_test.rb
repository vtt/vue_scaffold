require 'test_helper'

# File columns (VueScaffold::Attachments): a bytea column (Gadget#contract,
# its name and type kept beside it) and a text column holding base64
# (Gadget#photo). Forms send files over the socket; downloads are HTTP.
class FileColumnsTest < ScaffoldTestCase
  PNG = Base64.decode64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==').b
  PDF = "%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n".b

  setup { sign_in(data.admin) }

  def file(name, bytes, type = nil) = { 'filename' => name, 'content_type' => type, 'data' => Base64.strict_encode64(bytes) }
  def create(attrs) = scaffold(:post, '/en/gadgets', { name: 'Widget' }.merge(attrs))
  def update(gadget, attrs) = scaffold(:put, "/en/gadgets/#{gadget.id}", attrs.merge(lock_version: gadget.reload.lock_version))
  def row(gadget) = items(scaffold(:get, '/en/gadgets')).find { |i| i['id'] == gadget.id }
  def form(gadget) = scaffold(:get, "/en/gadgets/#{gadget.id}/edit").body.dig('_panel_', 'components').to_h { |c| [ c['column'], c ] }

  test 'a bytea column is a file; a text column declared form_ui :file keeps it in base64' do
    columns = Gadget.vs_normalized_config['columns']
    assert_equal [ 'file', 'file' ], columns['contract'].values_at('form_ui', 'ui').map(&:to_s)
    assert_equal({ 'storage' => 'binary', 'filename_column' => 'contract_filename', 'content_type_column' => 'contract_content_type', 'max_size' => 1.megabyte },
                 columns['contract']['options'].slice('storage', 'filename_column', 'content_type_column', 'max_size'))
    assert_equal [ 'base64', 10.megabytes ], columns['photo']['options'].values_at('storage', 'max_size')
    assert_not columns['contract'].key?('search_sql')
    assert_not_includes Gadget.vs_normalized_config.dig('search', 'columns').map(&:to_s), 'contract'
    assert_not columns['photo']['sortable']
  end

  test 'saves an upload with its name and type; lists show its size without loading it' do
    assert_equal 201, create(contract: file('terms.pdf', PDF), photo: file('me.png', PNG, 'image/png')).status
    gadget = Gadget.last
    assert_equal [ PDF, 'terms.pdf', 'application/pdf' ], [ gadget.contract, gadget.contract_filename, gadget.contract_content_type ]
    assert_equal Base64.strict_encode64(PNG), gadget.photo
    cell = row(gadget)['contract']['value']
    assert_equal({ 'filename' => 'terms.pdf', 'content_type' => 'application/pdf', 'size' => PDF.bytesize, 'url' => "/en/gadgets/#{gadget.id}/attachment?column=contract" }, cell)
    photo = row(gadget)['photo']['value']
    assert_equal [ PNG.bytesize, 'widget-photo' ], photo.values_at('size', 'filename') # no name column: from the label (no type: the list does not read the file)
    assert_equal 'widget-photo.png', form(gadget)['photo']['value']['filename'] # the type found from the bytes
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
    assert_equal [ PNG, 'scan.png', 'image/png' ], [ gadget.reload.contract, gadget.contract_filename, gadget.contract_content_type ]
    result = update(gadget, contract: nil)
    assert_equal 200, result.status
    assert_nil result.body.dig('item', 'contract', 'value')
    assert_equal [ nil, nil, nil ], [ gadget.reload.contract, gadget.contract_filename, gadget.contract_content_type ]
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
    assert_equal [ PNG, Base64.strict_encode64(PNG), 'scan.png' ], [ back.contract, back.photo, back.contract_filename ]
  end

  test 'restoring a version brings its file back; the preview shows sizes' do
    create(contract: file('terms.pdf', PDF))
    gadget = Gadget.last
    update(gadget, contract: file('scan.png', PNG))
    created = VueScaffold::Audit.where(item_type: 'Gadget', item_id: gadget.id, event: 'created').last
    nesting = { _nesting_: { parent: 'Gadget', parent_id: gadget.id, association: 'audits' } }
    preview = scaffold(:put, "/en/audits/#{created.id}/restore", nesting.merge(_preview_: true))
    assert_equal 200, preview.status
    text = preview.body.dig('_preview_', 'text')
    assert_includes text, "#{PNG.bytesize} Bytes"
    assert_includes text, "#{PDF.bytesize} Bytes"
    assert_equal 200, scaffold(:put, "/en/audits/#{created.id}/restore", nesting).status
    assert_equal [ PDF, 'terms.pdf', 'application/pdf' ], gadget.reload.values_at(:contract, :contract_filename, :contract_content_type)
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

  test 'exports keep bytea as base64 and imports decode it' do
    exported = VueScaffold::Attachments.json_value(Gadget, 'contract', PNG)
    assert_equal Base64.strict_encode64(PNG), exported
    assert_equal({ 'contract' => PNG, 'name' => 'x' }, VueScaffold::Attachments.restore_attributes(Gadget, { 'contract' => exported, 'name' => 'x' }))
  end
end
