require_relative 'snapshot'

# Base class of the gem's request tests: scaffold calls go through the socket
# dispatcher (as the browser's do), with the session an HTTP login created, or
# with a visitor's session (no user).
class ScaffoldTestCase < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include ActionCable::TestHelper
  include Snapshot

  # client payload (navigation, translations): left out of snapshots
  TRANSPORT_KEYS = %w[_navbar_ _i18n_].freeze

  Result = Struct.new(:status, :status_text, :body, keyword_init: true) do
    def to_snapshot = { 'status' => status, 'status_text' => status_text, 'body' => body.is_a?(Hash) ? body.except(*TRANSPORT_KEYS) : body }
  end

  attr_reader :data

  setup do
    VueScaffold.config.cache.clear
    VueScaffold::Model.clear_configs
    VueScaffold::Authenticator::THROTTLE_FALLBACK.clear # (every test comes from the same IP address)
    @data = GemData.build
  end

  def sign_in(user)
    post '/en/sessions', params: { login: user.login, password: GemData::PASSWORD }, as: :json
    assert_response :ok, "sign in as #{user.login} failed"
  end

  def as(user) = (reset!; sign_in(user))

  def scaffold(method, path, params = {}, time_zone: nil)
    record = VueScaffold::Cable.session_record(cookies[VueScaffold::Cable.session_key])
    dispatch(record, method, path, params, time_zone: time_zone)
  end

  # The session's token for starting a connect or a confirmation (what the
  # profile's links carry; Authenticator.step_token)
  def step_token
    record = VueScaffold::Cable.session_record(cookies[VueScaffold::Cable.session_key])
    token = record.data['vs_step_token'] || SecureRandom.urlsafe_base64(24)
    record.update!(data: record.data.merge('vs_step_token' => token)) unless record.data['vs_step_token']
    token
  end

  # A visitor who is not signed in: a session without a user.
  def visit(method, path, params = {})
    @visitor ||= ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: {})
    dispatch(@visitor, method, path, params)
  end

  def items(result) = result.body.dig('_scaffold_', 'items')

  # a site-wide permission (dashboard, help) for a group, its members' caches renewed
  def grant_site(name, group = data[:group])
    group.permissions.create!(name: name)
    group.users.each { |u| bump(u) }
  end

  def assert_scaffold_snapshot(name, result) = assert_snapshot(name, result.to_snapshot)

  # a user of the dummy app (not in any group)
  def user(login, **attrs) = VueScaffold::User.create!({ login: login, name: login.capitalize, email: "#{login}@example.org", password: GemData::PASSWORD, enabled: true }.merge(attrs))

  # permissions changed in the database: the user's cached rules are stale
  def bump(user) = VueScaffold::User.where(id: user.id).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP)

  # Export files (a header line, then encrypted chunks) as a
  # document to read and change in tests: the header's fields, 'schema', and
  # 'records' as a tree again (each record with its '_model' and its
  # '_children_' by association); seal writes such a
  # document back as a file (the schema taken from the records it holds).
  # Uploads a file to an import action; an import queued (the background
  # job) is run, and its result, sent to the user's socket, returned as the
  # response's '_message_' (other answers as they are: a question, a 403).
  def import_file(path, file, params = {})
    upload = Tempfile.new([ 'export', '.vsdump' ])
    upload.binmode
    upload.write(file.is_a?(String) ? file : seal(file))
    upload.close
    post path, params: params.merge(files: [ Rack::Test::UploadedFile.new(upload.path, 'application/octet-stream') ])
    import_answer
  ensure
    upload&.unlink
  end

  # the answer to an import request (a file, or the token of one kept)
  def import_answer
    body = response.body.present? ? (JSON.parse(response.body) rescue {}) : {}
    queued = body['_import_']
    return body unless queued
    perform_enqueued_jobs(only: VueScaffold::ImportJob)
    signals = ActionCable.server.pubsub.instance_variable_get(:@channels_data).to_h.values.flatten.map { |m| JSON.parse(m) rescue {} }
    done = signals.reverse.find { |m| m['type'] == 'import' && m['id'] == queued['id'] && m['state'] == 'done' }
    body.merge('_message_' => done&.dig('message'), '_done_' => done)
  end

  # Opens models to visitors: the built-in Anonymous group holds every
  # permission on them, model-wide (not their children's: descendants off),
  # as a site admin would grant it (what scaffold :public used to give).
  def open_to_visitors(*models, names: VueScaffold::Models::Permission::NAMES - VueScaffold::Models::Permission::SITE_WIDE)
    VueScaffold::Group.ensure_anonymous!
    models.each do |model|
      names.each do |name|
        VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: name, item_type: model.name, permissible_self: true, permissible_descendants: false, enabled: true)
      end
    end
  end

  def unseal(file)
    return file if file.is_a?(Hash)
    lines = file.to_s.lines
    header = JSON.parse(lines.shift)
    key = VueScaffold::Serialization.chunk_key(header['salt'])
    payloads = lines.each_with_index.map { |line, i| VueScaffold::Serialization.open_chunk(key, header['file'], i, line) }
    nodes = {}
    roots = []
    payloads.each do |payload|
      Array(payload['records']).each do |entry|
        node = entry.except('_parent')
        nodes[[ entry['_model'], entry['id'].to_s ]] = node
        parent = entry['_parent']
        next roots << node unless parent
        owner = nodes[[ parent['model'], parent['id'].to_s ]] || nodes.values.find { |n| n['id'].to_s == parent['id'].to_s }
        ((owner['_children_'] ||= {})[parent['association']] ||= []) << node
      end
    end
    header.merge('schema' => payloads.first['schema'], 'records' => roots, 'count' => roots.size, 'lines' => lines.size)
  end

  def seal(document)
    return document if document.is_a?(String)
    document = document.deep_stringify_keys
    model = document['model']
    file_id = SecureRandom.hex(16)
    salt = SecureRandom.hex(16)
    key = VueScaffold::Serialization.chunk_key(salt)
    entries = []
    schema = (document['schema'] || {}).deep_dup
    seen = Hash.new { |h, k| h[k] = { 'columns' => [], 'associations' => [] } }
    walk = lambda do |node, parent|
      name = node['_model'] || model
      entry = node.except('_children_').merge('_model' => name)
      entry['_parent'] = parent if parent
      entries << entry
      seen[name]['columns'] |= node.keys - [ '_children_', '_model', VueScaffold::Auditable::COLUMN ]
      (node['_children_'] || {}).each do |assoc, children|
        seen[name]['associations'] |= [ assoc ]
        children.each { |child| walk.(child, { 'model' => name, 'id' => node['id'], 'association' => assoc }) }
      end
    end
    Array(document['records']).each { |node| walk.(node, nil) }
    seen.each { |name, info| schema[name] = info.merge('associations' => info['associations'] | Array(schema.dig(name, 'associations'))) } # (what the records hold)
    chunks = [ { 'schema' => schema } ] + entries.each_slice(VueScaffold::Serialization::CHUNK_SIZE).map { |slice| { 'records' => slice } }
    chunks << { 'end' => { 'chunks' => chunks.size - 1, 'records' => entries.size } }
    header = { 'format' => 'vue_scaffold', 'version' => VueScaffold::Serialization::VERSION, 'model' => model, 'file' => file_id, 'salt' => salt,
               'check' => VueScaffold::Serialization.key_check(key, file_id), 'compression' => 'deflate' }
    ([ header.to_json ] + chunks.each_with_index.map { |payload, i| VueScaffold::Serialization.seal_chunk(key, file_id, i, payload) }).join("\n") + "\n"
  end

  private

  def dispatch(record, method, path, params, time_zone: nil)
    params = params.to_h { |k, v| [ k.to_s, k.to_s.match?(/\A_(searching|sorting|pagination|nesting|refresh)_\z/) && !v.is_a?(String) ? v.to_json : v ] }
    result = VueScaffold::Cable::Dispatcher.new(session_record: record, ip: request&.remote_ip || '192.0.2.7', base_url: 'http://www.example.com', client: nil)
                                         .call(path: path, verb: method.to_s.upcase, params: params, time_zone: time_zone)
    Result.new(status: result.status, status_text: result.status_text, body: result.json.nil? ? nil : JSON.parse(result.json.to_json))
  end
end
