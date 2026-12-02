require 'test_helper'

# An app's API signed in with API tokens (VueScaffold::ApiAuthentication):
# the login and token in headers; wrong tokens counted and audited, and the
# login locked for API use at the lockout limit.
class ApiAuthenticationTest < ScaffoldTestCase
  def user = data.member
  def token = (@token ||= SecureRandom.alphanumeric(50).tap { |t| user.reload.tokens['api'] = t; user.save!(validate: false) })
  def headers(key = token, login: user.login, operator: nil) = { 'Token-Login' => login, 'Token-Key' => key, 'Token-Operator' => operator }.compact
  def call(key = token, **options) = (get('/api/projects', headers: headers(key, **options)); response.status)
  def security_messages = VueScaffold::Audit.unscoped.where(event: 'security', item_id: user.id).order(:created_at).pluck(:message)

  test 'a request with the login and its token is signed in as that user, with what the user may read' do
    assert_equal 200, call
    body = JSON.parse(response.body)
    assert_equal [ user.login, [ 'Apollo' ] ], [ body['login'], body['names'] ] # the member reads Apollo only
  end

  test 'refused alike: no headers, an unknown or disabled login, a wrong or short token' do
    token
    get '/api/projects'
    assert_equal 403, response.status
    assert_equal 403, call(login: 'nobody')
    assert_equal 403, call('wrong')
    user.reload.tokens['api'] = 'short'; user.save!(validate: false)
    assert_equal 403, call('short')
    user.reload.update_columns(enabled: false)
    @token = nil
    assert_equal 403, call
  end

  test 'changes made through the API name the user, the operator and the path in the audit trail' do
    group = data[:group]
    group.permissions.find_by!(name: 'update', item: data[:project]).update!(permissible_self: true) # the project itself, not only below it
    bump(user)
    put "/api/projects/#{data[:project].id}", params: { name: 'Apollo 2' }, headers: headers(operator: 'nightly sync')
    assert_equal 200, response.status
    audit = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: data[:project].id, event: 'updated').order(:created_at).last
    assert_equal [ "#{user.login} (nightly sync)", "/api/projects/#{data[:project].id}" ], [ audit.operator, audit.api ]
    assert_equal [ nil, nil, nil, nil ], VueScaffold::Audit.data.values_at(:api, :user_login, :user_id, :ip_address) # put back after the request
  end

  test 'wrong tokens are audited and lock the login for API use (not for the site) at the limit; a right one resets the count' do
    token
    attempts = VueScaffold::Security.lockout_attempts
    (attempts - 1).times { assert_equal 403, call('wrong') }
    assert_equal 200, call # the right token: the count starts again
    assert_equal 0, user.reload.counters['api_attempts']
    attempts.times { call('wrong') }
    assert_equal 403, call # locked, the right token too
    assert_equal [ 'failed_api' ] * (2 * attempts - 2) + [ 'locked_api' ], security_messages.last(2 * attempts - 1)
    assert_equal 200, (post('/en/sessions', params: { login: user.login, password: GemData::PASSWORD }, as: :json); response.status) # the site's sign-in is not locked
    travel(VueScaffold::Security.lockout_expiry + 1.second) { assert_equal 200, call } # unlocked after a while
  end
end
