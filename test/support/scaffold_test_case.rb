require_relative 'snapshot'

# Base class of the gem's request tests: scaffold calls go through the socket
# dispatcher (as the browser's do), with the session an HTTP login created, or
# with a visitor's session (no user).
class ScaffoldTestCase < ActionDispatch::IntegrationTest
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

  # Export files are encrypted (serialization_encryption_key): an export
  # with its records decrypted, and a document whose records are a list
  # encrypted back, as an export would be.
  def unseal(document)
    document = JSON.parse(document) if document.is_a?(String)
    return document unless document['encrypted']
    records = VueScaffold::Serialization.encryptor(VueScaffold::Serialization.encryption_key, document['salt']).decrypt_and_verify(document['records'])
    document.merge('records' => JSON.parse(records))
  end

  def seal(document)
    return document unless document.is_a?(Hash) && document.deep_stringify_keys['records'].is_a?(Array)
    document = document.deep_stringify_keys
    salt = SecureRandom.hex(16)
    document.merge('encrypted' => true, 'salt' => salt, 'records' => VueScaffold::Serialization.encryptor(VueScaffold::Serialization.encryption_key, salt).encrypt_and_sign(document['records'].to_json))
  end

  private

  def dispatch(record, method, path, params, time_zone: nil)
    params = params.to_h { |k, v| [ k.to_s, k.to_s.match?(/\A_(searching|sorting|pagination|nesting|refresh)_\z/) && !v.is_a?(String) ? v.to_json : v ] }
    result = VueScaffold::Cable::Dispatcher.new(session_record: record, ip: request&.remote_ip || '192.0.2.7', base_url: 'http://www.example.com', client: nil)
                                         .call(path: path, verb: method.to_s.upcase, params: params, time_zone: time_zone)
    Result.new(status: result.status, status_text: result.status_text, body: result.json.nil? ? nil : JSON.parse(result.json.to_json))
  end
end
