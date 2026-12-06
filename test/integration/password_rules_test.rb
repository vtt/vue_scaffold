require 'test_helper'

# The site's password rules (session_password_complexity, with
# session_password_minimum_length) and the one-time passwords it requires
# (session_mfa_required): set up at the next sign-in, by password, on the
# sign-in pages or after a single sign-on.
class PasswordRulesTest < ScaffoldTestCase
  def setting(name, value)
    VueScaffold::Configuration.find_or_initialize_by(name: name).tap { |c| c.category = 'integer'; c.value = value.to_s }.then { |c| VueScaffold.trusted_write { c.save! } }
    VueScaffold::Model.clear_configs
  end

  def member = data.member
  def totp(secret) = ROTP::TOTP.new(secret).now

  test 'the rules by complexity: spaces never, then letters and digits, cases, symbols' do
    error = ->(password) { VueScaffold::Security.password_error(password) }
    setting('session_password_complexity', 0)
    assert_not_nil error.call(' ' * 20)
    assert_not_nil error.call('short')
    assert_nil error.call('just letters')
    setting('session_password_complexity', 1)
    assert_not_nil error.call('just letters')
    assert_nil error.call('letters and 1 digit')
    setting('session_password_complexity', 2)
    assert_not_nil error.call('letters and 1 digit')
    assert_nil error.call('Letters and 1 digit')
    setting('session_password_complexity', 3)
    assert_not_nil error.call('Letters and 1 digit')
    assert_nil error.call('Letters, 1 digit!')
    assert_equal 'Too simple: At least 8 characters, with upper and lower case letters, digits and symbols', error.call('x')
    setting('session_password_complexity', 9)                                  # (kept within 0-3)
    assert_equal '3', VueScaffold::Configuration.unscoped.find_by(name: 'session_password_complexity').value
  end

  test 'a site admin setting a password follows the rules too' do
    sign_in(data.admin)
    result = scaffold(:put, "/en/users/#{member.id}", { password: 'password', password_confirmation: 'password', lock_version: member.reload.lock_version })
    assert_equal 406, result.status
    assert_includes result.body.dig('errors', 'password', 0), 'Too simple'
  end

  test 'required for site admins: a site admin sets one up at sign-in; a member is not asked' do
    setting('session_mfa_required', 1)
    admin = data.admin
    post '/en/sessions', params: { login: admin.login, password: GemData::PASSWORD }, as: :json
    assert_equal 428, response.status
    secret = response.parsed_body['otp_secret']
    assert secret.present?
    post '/en/sessions', params: { login: admin.login, password: GemData::PASSWORD, otp: '000000' }, as: :json
    assert_equal 424, response.status
    post '/en/sessions', params: { login: admin.login, password: GemData::PASSWORD, otp: totp(secret) }, as: :json
    assert_equal 200, response.status
    assert_equal secret, admin.reload.tokens['otp']
    reset!
    post '/en/sessions', params: { login: member.login, password: GemData::PASSWORD }, as: :json
    assert_equal 200, response.status
  end

  test 'the levels: managers and group admins at 2, everyone at 3, kiosk users never' do
    manager = user('mgr')
    VueScaffold::Membership.create!(user: manager, group: data[:group], role: VueScaffold::Membership::MANAGER, enabled: true)
    kiosk = user('kiosk', immutable: true)
    setting('session_mfa_required', 2)
    assert VueScaffold::Security.mfa_required?(manager)
    assert VueScaffold::Security.mfa_required?(data.admin)
    assert_not VueScaffold::Security.mfa_required?(member)
    setting('session_mfa_required', 3)
    assert VueScaffold::Security.mfa_required?(member)
    assert_not VueScaffold::Security.mfa_required?(kiosk)
    setting('session_mfa_required', 0)
    assert_not VueScaffold::Security.mfa_required?(data.admin)
  end

  test 'the sign-in pages: the code step shows the secret to set up, and a code from it signs in' do
    setting('session_mfa_required', 3)
    post '/en/login', params: { login: member.login, password: GemData::PASSWORD }
    assert_redirected_to '/en/login/code'
    get '/en/login/code'
    assert_includes response.body, '<svg'
    secret = session[:vs_otp_setup]['secret'] # (this session's own: none in the user's record)
    assert_nil member.reload.tokens['otp_pending']
    post '/en/login/code', params: { otp: '000000' }
    assert_includes response.body, '<svg'                                      # (wrong: the secret still shown)
    post '/en/login/code', params: { otp: totp(secret) }
    assert_response :see_other
    assert_equal member.id, session[:user_id]
    assert_equal secret, member.reload.tokens['otp']
  end

  test 'a reset with one required: turned on there, not skipped' do
    setting('session_mfa_required', 3)
    ActionMailer::Base.deliveries.clear
    post '/en/sessions/reset_password', params: { login: member.login, email: member.email }, as: :json
    token = member.reload.tokens['reset']
    post '/en/sessions/reset_password', params: { login: member.login, email: member.email, reset_password_token: token }, as: :json
    assert_equal true, response.parsed_body['otp_mandatory']
    secret = response.parsed_body['otp_secret']
    post '/en/sessions/reset_password', params: { login: member.login, email: member.email, reset_password_token: token, password: 'brand-new-pass-1', enable_otp: false }, as: :json
    assert_equal 428, response.status
    post '/en/sessions/reset_password', params: { login: member.login, email: member.email, reset_password_token: token, password: 'brand-new-pass-1', enable_otp: true, otp: totp(secret) }, as: :json
    assert_equal 200, response.status
    assert_equal secret, member.reload.tokens['otp']
  end
end
