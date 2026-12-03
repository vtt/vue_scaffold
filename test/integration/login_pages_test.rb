require 'test_helper'

# The sign-in pages (VueScaffold::LoginsController) for an app's own pages
# (PagesController includes VueScaffold::Authentication): to the sign-in
# page and back, with the login dialog's rules (VueScaffold::Authenticator).
class LoginPagesTest < ScaffoldTestCase
  def user = data.member
  def session_cookie = cookies[VueScaffold::Cable.session_key]
  def totp(secret) = ROTP::TOTP.new(secret).now

  def sign_in_page(login: user.login, password: GemData::PASSWORD)
    post '/en/login', params: { login: login, password: password }
  end

  test 'a page needs a signed-in user: to the sign-in page, then back' do
    get '/secret'
    assert_redirected_to '/en/login'
    assert_equal 303, response.status
    follow_redirect!
    assert_response :ok
    assert_select 'form[action=?] input[name=login]', '/en/login'
    assert_select 'input[name=password][type=password]'
    before = session_cookie
    sign_in_page
    assert_redirected_to '/secret'
    assert_not_equal before, session_cookie # a new session: no session fixation
    follow_redirect!
    assert_equal 'secret member', response.body
  end

  test 'pages allowed without a user, and other requests answered 401' do
    get '/home'
    assert_equal 'home ', response.body
    get '/secret', as: :json
    assert_response :unauthorized
    get '/secret', xhr: true
    assert_response :unauthorized
  end

  test 'a form sent after the session ended goes to the sign-in page, then back to the page it came from' do
    post '/secret', headers: { 'Referer' => 'http://www.example.com/secret?tab=2' }
    assert_redirected_to '/en/login'
    sign_in_page
    assert_redirected_to '/secret?tab=2'
    post '/secret', headers: { 'Referer' => 'http://evil.example/steal' } # (signed in: no sign-in page)
    assert_redirected_to '/secret'
  end

  test 'a wrong password: the page again, saying so, and counted towards the lockout' do
    sign_in_page(password: 'wrong-password')
    assert_response :unprocessable_content
    assert_select '.vs-alert', 'Invalid login or password'
    assert_select 'input[name=login][value=?]', user.login
    assert_equal 1, user.reload.counters['password_attempts']
    VueScaffold::Security.lockout_attempts.times { sign_in_page(password: 'wrong-password') }
    sign_in_page
    assert_select '.vs-alert', /Too many failed attempts/
  end

  test 'only a path of this site is gone back to' do
    [ '//evil.example/x', 'https://evil.example/x', '/\\evil.example', "/x\nLocation: //evil" ].each do |target|
      reset!
      get '/en/login', params: { return_to: target }
      sign_in_page
      assert_redirected_to '/', "#{target.inspect} went back"
    end
    reset!
    get '/en/login', params: { return_to: '/secret?x=1' }
    sign_in_page
    assert_redirected_to '/secret?x=1'
  end

  test 'config.after_login_path when no page sent the user there' do
    saved = VueScaffold.config.after_login_path
    VueScaffold.config.after_login_path = ->(controller) { "/home?from=#{controller.controller_name}" }
    get '/en/login'
    sign_in_page
    assert_redirected_to '/home?from=logins'
  ensure
    VueScaffold.config.after_login_path = saved
  end

  test 'a one-time password: a second page, the code checked like the dialog' do
    secret = ROTP::Base32.random
    user.update_columns(tokens: user.tokens.merge('otp' => secret))
    get '/secret'
    sign_in_page
    assert_redirected_to '/en/login/code'
    follow_redirect!
    assert_select 'input[name=otp][autocomplete=one-time-code]'
    post '/en/login/code', params: { otp: '000000' }
    assert_response :unprocessable_content
    assert_select '.vs-alert', 'Invalid one time password'
    post '/en/login/code', params: { otp: totp(secret) }
    assert_redirected_to '/secret'
    get '/en/login/code' # done: nothing waits for a code
    assert_redirected_to '/en/login'
  end

  test 'a forced password change: the new password (one-time password offered), then back' do
    user.update_columns(force_password_change: true)
    get '/secret'
    sign_in_page
    assert_redirected_to '/en/login/password'
    follow_redirect!
    assert_select 'input[name=password][autocomplete=new-password]'
    assert_select '.vs-qr svg' # an authenticator app scans it
    secret = user.reload.tokens['otp_pending']
    assert_select '.vs-key', secret.scan(/.{1,4}/).join(' ')
    get '/secret'
    assert_redirected_to '/en/login' # not signed in until the password is changed
    post '/en/login/password', params: { password: 'brand-new-pass-1', password_confirmation: 'another-one-12' }
    assert_redirected_to '/en/login/password'
    follow_redirect!
    assert_select '.vs-alert', 'Password confirmation does not match'
    post '/en/login/password', params: { password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1', enable_otp: '1', otp: totp(secret) }
    assert_redirected_to '/secret'
    user.reload
    assert_equal [ false, secret ], [ user.force_password_change, user.tokens['otp'] ]
    assert user.authenticate('brand-new-pass-1')
  end

  test 'a password reset: the token emailed, typed in, then a new password that signs in' do
    get '/en/login'
    assert_select 'a[href=?]', '/en/login/reset'
    get '/en/login/reset'
    post '/en/login/reset', params: { login: user.login, email: 'not-theirs@example.org' }
    assert_response :unprocessable_content
    assert_select '.vs-alert', 'Invalid login or email address'
    assert_emails(1) { post '/en/login/reset', params: { login: user.login, email: user.email } }
    assert_redirected_to '/en/login/password'
    follow_redirect!
    assert_select '.vs-notice', /Reset password token has been sent/
    assert_select 'input[name=reset_password_token]'
    post '/en/login/password', params: { reset_password_token: 'wrong-token' }
    assert_response :unprocessable_content
    assert_select '.vs-alert', 'Invalid reset password token'
    post '/en/login/password', params: { reset_password_token: user.reload.tokens['reset'] }
    assert_redirected_to '/en/login/password'
    follow_redirect!
    assert_select 'input[name=password_confirmation]'
    post '/en/login/password', params: { password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1' }
    assert_redirected_to '/'
    get '/secret'
    assert_equal 'secret member', response.body
  end

  test 'a reset from the pages: wrong logins and emails from one IP address refused for a while, like the dialog' do
    VueScaffold::Security.lockout_attempts.times { |i| post '/en/login/reset', params: { login: user.login, email: "guess-#{i}@example.org" } }
    assert_no_emails { post '/en/login/reset', params: { login: user.login, email: user.email } }
    assert_response :too_many_requests
    assert_select '.vs-alert', 'Too many attempts. Please try again in a few minutes.'
    post '/en/sessions/reset_password', params: { login: user.login, email: user.email }, as: :json # one count for both
    assert_response :too_many_requests
  end

  test 'a checked password gets a new session id before a step is kept in it (no taking over a forced change)' do
    user.update_columns(force_password_change: true)
    get '/en/login'
    planted = session_cookie
    sign_in_page
    assert_redirected_to '/en/login/password'
    assert_not_equal planted, session_cookie
    attacker = open_session
    attacker.cookies[VueScaffold::Cable.session_key] = planted
    attacker.get '/en/login/password'
    assert_equal '/en/login', URI(attacker.response.location).path # the planted session holds nothing
  end

  test 'immutable users are never locked, but their wrong passwords count against the IP address' do
    kiosk = VueScaffold::User.create!(login: 'kiosk', name: 'Kiosk', email: 'kiosk@example.org', password: GemData::PASSWORD, enabled: true, immutable: true)
    VueScaffold::Security.lockout_attempts.times { sign_in_page(login: 'kiosk', password: 'wrong-password') }
    assert_nil kiosk.reload.counters['password_attempts'] # the account itself: never locked
    sign_in_page(login: 'kiosk')
    assert_response :unprocessable_content
    assert_select '.vs-alert', /Too many failed attempts/
    sign_in_page # another user, from here: their own lockout only
    assert_redirected_to '/'
    travel(VueScaffold::Security.lockout_expiry + 1.second) do
      reset!
      sign_in_page(login: 'kiosk')
      assert_redirected_to '/'
    end
  end

  test 'a new password clears the failed attempts, and signs the user out everywhere else' do
    elsewhere = open_session
    elsewhere.post '/en/login', params: { login: user.login, password: GemData::PASSWORD }
    elsewhere.get '/secret'
    assert_equal 'secret member', elsewhere.response.body
    user.reload.update_columns(counters: user.counters.merge('password_attempts' => VueScaffold::Security.lockout_attempts - 1))
    post '/en/login/reset', params: { login: user.login, email: user.email }
    post '/en/login/password', params: { reset_password_token: user.reload.tokens['reset'] }
    post '/en/login/password', params: { password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1' }
    assert_equal 0, user.reload.counters['password_attempts']
    elsewhere.get '/secret'
    assert_equal [ 303, '/en/login' ], [ elsewhere.response.status, URI(elsewhere.response.location).path ] # signed out there
  end

  test 'the socket takes a session cookie, never a stored session id handed in as one' do
    sign_in_page
    stored = VueScaffold::Cable.session_record(session_cookie).session_id
    assert stored.start_with?('2::')
    assert_nil VueScaffold::Cable.session_record(stored)
  end

  test 'signing out: a new session, then the sign-in page or the page given' do
    sign_in_page
    before = session_cookie
    post '/en/logout', params: { return_to: '/home' }
    assert_redirected_to '/home'
    assert_not_equal before, session_cookie
    follow_redirect!
    assert_equal 'home ', response.body
    get '/secret'
    assert_redirected_to '/en/login'
    sign_in_page
    delete '/en/logout'
    assert_redirected_to '/en/login'
    follow_redirect!
    assert_select '.vs-notice', 'You are signed out.'
  end

  test "the gem's own controllers never send to the sign-in page: the Vue client signs in with its dialog" do
    [ VueScaffold::ShellController, VueScaffold::SessionsController, VueScaffold::AttachmentsController,
      VueScaffold::SerializationController, VueScaffold::LoginsController ].each do |controller|
      assert controller.ancestors.include?(VueScaffold::Authentication), controller.name
      assert_not controller._process_action_callbacks.any? { |c| c.filter == :require_authentication }, controller.name
    end
    get '/en/projects' # a scaffold screen, not signed in: the page shell, the dialog in it
    assert_response :ok
    project = Project.create!(name: 'Import here') # an app's scaffold HTTP route (VueScaffold::Controller): its own checks
    post "/en/projects/#{project.id}/import"
    assert_not_equal 303, response.status
  end

  test 'the pages can be customized: the layout, and the views at the same paths in the app' do
    get '/en/login'
    assert_select 'html[data-vs-theme]'
    assert_select 'main.vs-login .vs-login-header h1', 'Sign in'
    assert_select '.vs-login-header p', 'Dummy' # the site's title (site_title)
    assert_select 'title', 'Sign in · Dummy'
    assert_select 'head style', /--vs-login-accent/
    saved = VueScaffold.config.login_layout
    VueScaffold.config.login_layout = false # (an app's own: 'application')
    get '/en/login'
    assert_select 'html[data-vs-theme]', 0 # no layout of the gem's
    assert_select 'style', 0
    assert_select 'main.vs-login form[action=?]', '/en/login'
  ensure
    VueScaffold.config.login_layout = saved
  end

  test 'the dialog and the pages share the rules: a sign-in in the dialog gives a new session too, its sockets reconnecting' do
    get '/home'
    before = session_cookie
    old = VueScaffold::Cable.session_record(before).session_id
    dropped = []
    VueScaffold::Cable.singleton_class.alias_method(:disconnect_sessions_before_test, :disconnect_sessions)
    VueScaffold::Cable.define_singleton_method(:disconnect_sessions) { |ids, reconnect: false| dropped << [ ids, reconnect ] }
    begin
      post '/en/sessions', params: { login: user.login, password: GemData::PASSWORD }, as: :json
    ensure
      VueScaffold::Cable.singleton_class.alias_method(:disconnect_sessions, :disconnect_sessions_before_test)
      VueScaffold::Cable.singleton_class.remove_method(:disconnect_sessions_before_test)
    end
    assert_response :ok
    assert_not_equal before, session_cookie
    assert_equal [ [ old, true ] ], dropped # the old session's sockets: opened again by the browser, with the new
    get '/secret'
    assert_equal 'secret member', response.body
  end
end
