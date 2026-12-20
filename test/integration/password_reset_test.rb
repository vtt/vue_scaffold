require 'test_helper'

# Password reset by email token, and one-time passwords (TOTP): enabling
# them, signing in with them, and how a reset treats them.
class PasswordResetTest < ScaffoldTestCase
  NEW_PASSWORD = 'a brand new password 2'

  def user = data.member

  def reset(params = {})
    post '/en/sessions/reset_password', params: { login: user.login, email: user.email }.merge(params), as: :json
    response.status
  end

  def login(password: GemData::PASSWORD, otp: nil)
    post '/en/sessions', params: { login: user.login, password: password, otp: otp }.compact, as: :json
    response.status
  end

  # The token from the reset email.
  def request_token
    ActionMailer::Base.deliveries.clear
    assert_equal 200, reset
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ user.email ], mail.to
    assert_equal [ 'Dummy', "[Dummy] Password reset token for login '#{user.login}'" ], [ mail[:from].display_names.first, mail.subject ] # from the site, by its title
    assert_equal [ [ 'noreply@www.example.com' ], [ VueScaffold::Configuration['site_email'] ] ], [ mail.from, mail.reply_to ] # (noreply@ the site_host; replies: the site admin)
    user.reload.tokens['reset'].tap { |token| assert_includes mail.body.encoded, token }
  end

  def signed_in? = scaffold(:get, '/en/projects').status == 200
  def totp(secret, at = Time.now) = ROTP::TOTP.new(secret).at(at)

  def enable_otp
    secret = ROTP::Base32.random
    user.tokens['otp'] = secret
    user.save!(validate: false)
    secret
  end

  # --- password reset ---

  test 'turned off (session_reset_password_enabled): no code is sent, none is taken, and the page knows' do
    token = request_token
    VueScaffold::Configuration.unscoped.find_by!(name: 'session_reset_password_enabled').update!(value: 'false')
    ActionMailer::Base.deliveries.clear
    assert_equal 403, reset
    assert_equal 'Password reset is turned off. Please ask an administrator.', JSON.parse(response.body)['message']
    assert_empty ActionMailer::Base.deliveries
    assert_equal 403, reset(reset_password_token: token, password: NEW_PASSWORD) # a code sent before: not taken either
    assert_equal 200, login # the password is unchanged
    assert_equal false, VueScaffold::Models::Configuration.client_settings['session_reset_password_enabled'] # the dialog hides its reset link
  end

  test 'turned off: a password change required at sign-in still goes through (its token from signing in)' do
    VueScaffold::Configuration.unscoped.find_by!(name: 'session_reset_password_enabled').update!(value: 'false')
    user.update!(force_password_change: true)
    assert_equal 200, login
    token = JSON.parse(response.body)['reset_password_token']
    ActionMailer::Base.deliveries.clear
    assert_equal 403, reset # no code sent, even to this user
    assert_empty ActionMailer::Base.deliveries
    assert_equal 200, reset(reset_password_token: token, password: NEW_PASSWORD)
    assert_not user.reload.force_password_change
    assert_equal 200, login(password: NEW_PASSWORD)
    assert_equal 403, reset(reset_password_token: 'anything', password: 'x' * 20) # no longer required: refused again
  end

  test 'a reset: the token is emailed, checked, and sets a new password that signs the user in' do
    token = request_token
    assert_equal 200, reset(reset_password_token: token) # the dialog checks the token first
    assert_equal 200, reset(reset_password_token: token, password: NEW_PASSWORD)
    assert signed_in?
    assert_equal '', user.reload.tokens['reset'] # used up
    assert_equal 406, reset(reset_password_token: token, password: 'yet another password 3')
    reset!
    assert_equal 403, login
    assert_equal 200, login(password: NEW_PASSWORD)
  end

  test 'logins and emails that do not belong together, typed too often from one IP address: refused for a while (429)' do
    VueScaffold::Security.lockout_attempts.times do |i|
      assert_equal 406, reset(email: "guess-#{i}@example.org")
    end
    assert_no_emails { assert_equal 429, reset } # even the right pair, from here, for now
    assert_equal 429, reset(reset_password_token: 'anything')
    travel(VueScaffold::Security.lockout_expiry + 1.second) do
      assert_equal 200, reset
    end
  end

  test 'no email for a login and email that do not belong together' do
    ActionMailer::Base.deliveries.clear
    assert_equal 406, reset(email: 'someone.else@example.org')
    assert_empty ActionMailer::Base.deliveries
  end

  test 'a wrong, expired or short request changes nothing' do
    token = request_token
    assert_equal 406, reset(reset_password_token: 'wrong', password: NEW_PASSWORD)
    assert_equal 422, reset(reset_password_token: token, password: 'short') # too short: not set
    assert_equal 422, reset(reset_password_token: token, password: ' ' * 20) # only spaces: never
    assert_equal 422, reset(reset_password_token: token, password: 'no digits in this one') # (letters and digits, by default)
    assert_equal 409, reset(reset_password_token: token, password: GemData::PASSWORD) # the old password
    travel VueScaffold::Security.reset_password_expiry + 1.minute
    assert_equal 408, reset(reset_password_token: token, password: NEW_PASSWORD)
    assert_not signed_in?
    assert user.reload.authenticate(GemData::PASSWORD)
  end

  test 'guessing the token: after the lockout attempts it stops working, and a new one can be asked for later' do
    token = request_token
    VueScaffold::Security.lockout_attempts.times { reset(reset_password_token: 'guess', password: NEW_PASSWORD) }
    assert_equal 406, reset(reset_password_token: token, password: NEW_PASSWORD) # even the right one
    assert user.reload.authenticate(GemData::PASSWORD)
    travel VueScaffold::Security.lockout_expiry + 1.minute
    token = request_token # not locked out for good
    assert_equal 200, reset(reset_password_token: token, password: NEW_PASSWORD)
    assert signed_in?
  end

  # --- one-time passwords ---

  test 'a reset leaves one-time passwords off unless the user turns them on' do
    token = request_token
    reset(reset_password_token: token)
    assert_equal 200, reset(reset_password_token: token, password: NEW_PASSWORD, enable_otp: false, otp: ROTP::Base32.random)
    assert user.reload.tokens['otp'].blank?
    reset!
    assert_equal 200, login(password: NEW_PASSWORD) # no code asked
  end

  test 'turning one-time passwords on: the server issues the secret, and a code from it proves the app is set up' do
    token = request_token
    reset(reset_password_token: token)
    secret = JSON.parse(response.body)['otp_secret']
    assert_match(/\A[A-Z2-7]{32}\z/, secret)
    assert_equal 424, reset(reset_password_token: token, password: NEW_PASSWORD, enable_otp: true, otp: '000000')
    assert user.reload.tokens['otp'].blank?           # a wrong code: not turned on (and nothing else changed)
    assert user.authenticate(GemData::PASSWORD)
    assert_equal 200, reset(reset_password_token: token, password: NEW_PASSWORD, enable_otp: true, otp: totp(secret))
    assert_equal secret, user.reload.tokens['otp']
    reset!
    assert_equal 412, login(password: NEW_PASSWORD)
  end

  test 'signing in with a one-time password: required, checked, used once, locked after failures' do
    secret = enable_otp
    assert_equal 412, login                             # the dialog then asks for the code
    assert_equal 424, login(otp: '000000')
    code = totp(secret)
    assert_equal 200, login(otp: code)
    assert signed_in?
    reset!
    assert_equal 424, login(otp: code)                  # the same code again: refused
    travel 30.seconds
    assert_equal 200, login(otp: totp(secret))          # the next one
    reset!
    user.reload.update_columns(counters: user.counters.merge('otp_attempts' => 0))
    VueScaffold::Security.lockout_attempts.times { login(otp: '000000') }
    assert_equal 423, login(otp: totp(secret, 1.minute.from_now)) # locked, even with a good code
  end

  test 'with one-time passwords on, a reset needs a code too, and cannot replace the secret' do
    secret = enable_otp
    token = request_token
    assert_equal 200, reset(reset_password_token: token)
    body = JSON.parse(response.body)
    assert body['otp_required']
    assert_nil body['otp_secret']
    assert_equal 412, reset(reset_password_token: token, password: NEW_PASSWORD)              # the email alone is not enough
    assert_equal 424, reset(reset_password_token: token, password: NEW_PASSWORD, otp: '000000')
    assert user.reload.authenticate(GemData::PASSWORD)
    assert_equal 200, reset(reset_password_token: token, password: NEW_PASSWORD, otp: totp(secret), enable_otp: true)
    assert signed_in?
    assert_equal secret, user.reload.tokens['otp'] # kept
  end

  test 'an admin forcing a password change clears the one-time password (a lost phone)' do
    enable_otp
    user.update!(force_password_change: true)
    assert user.reload.tokens['otp'].blank?
  end

  test 'a forced password change at login can turn one-time passwords on, with a code' do
    user.update!(force_password_change: true)
    assert_equal 200, login
    body = JSON.parse(response.body)
    assert body['force_password_change']
    secret = body['otp_secret']
    assert secret.present?
    assert_equal 200, reset(reset_password_token: body['reset_password_token'], password: NEW_PASSWORD, enable_otp: true, otp: totp(secret))
    assert_equal secret, user.reload.tokens['otp']
    assert_not user.force_password_change
  end
end
