require 'test_helper'

# A signed-in user's own security for an app's own screens
# (VueScaffold::Authenticator): a new password with the current one, one-time
# passwords turned on and off by choice, connecting a single sign-on account
# only once they've signed in or confirmed it's them lately.
class OwnSecurityTest < ScaffoldTestCase
  FakeController = Struct.new(:session, :request) do
    def reset_session = session.clear
    def cookies = {}
  end

  setup do
    @user = data.member
    @controller = FakeController.new({}, ActionDispatch::TestRequest.create)
    @auth = VueScaffold::Authenticator.new(@controller)
    Thread.current[:current_user] = @user
  end

  teardown { Thread.current[:current_user] = nil }

  def setting(name, value)
    VueScaffold::Configuration.find_or_initialize_by(name: name).tap { |c| c.category = 'integer'; c.value = value.to_s }.then { |c| VueScaffold.trusted_write { c.save! } }
    VueScaffold::Model.clear_configs
  end

  def code(secret) = ROTP::TOTP.new(secret).now

  test 'a new password: the current one asked (a wrong one counted), the rules kept, a notice emailed' do
    change = ->(current, password, confirmation = password) { @auth.change_own_password(@user.reload, current: current, password: password, confirmation: confirmation) }
    assert_equal :invalid, change.('not it', 'A-new-pass-2')
    assert_equal 1, @user.reload.counters['password_attempts']
    assert_equal :mismatch, change.(GemData::PASSWORD, 'A-new-pass-2', 'Another-3')
    assert_equal :same, change.(GemData::PASSWORD, GemData::PASSWORD)
    assert_kind_of String, change.(GemData::PASSWORD, 'a')                                      # (the rules' message)
    assert_enqueued_emails(1) { assert_equal :ok, change.(GemData::PASSWORD, 'A-new-pass-2') }
    assert @user.reload.authenticate('A-new-pass-2')
    assert_equal 0, @user.counters['password_attempts']
    assert VueScaffold::Audit.exists?(item_id: @user.id, message: 'password_changed')
  end

  test 'a first password (single sign-on only): only signed in or confirmed lately' do
    VueScaffold.trusted_write { VueScaffold::Audit.disable { @user.update_columns(password_digest: nil) } }
    assert_equal :reauthenticate, @auth.change_own_password(@user.reload, current: '', password: 'A-new-pass-2', confirmation: 'A-new-pass-2')
    @auth.confirmed!
    assert_equal :ok, @auth.change_own_password(@user.reload, current: '', password: 'A-new-pass-2', confirmation: 'A-new-pass-2')
  end

  test 'one-time passwords by choice: on with a code from the secret offered, off with a code; never off while the site asks one' do
    secret = @auth.own_otp_secret(@user)
    assert_equal secret, @auth.own_otp_secret(@user)                                              # (this session's, the same until used)
    assert_equal :invalid, @auth.turn_on_own_otp(@user.reload, '000000')
    assert_enqueued_emails(1) { assert_equal :ok, @auth.turn_on_own_otp(@user.reload, code(secret)) }
    assert_equal secret, @user.reload.tokens['otp']
    assert_nil @auth.own_otp_secret(@user)
    assert_equal :already, @auth.turn_on_own_otp(@user, code(secret))
    assert_match '<svg', VueScaffold::Authenticator.otp_qr_svg('example.org', @user.login, secret)
    title = VueScaffold.site_title
    assert_equal "#{title} (test)", VueScaffold.otp_issuer                                       # (the site's title, its environment outside production)
    assert_equal "otpauth://totp/#{ERB::Util.url_encode("#{title} (test)")}:#{@user.login}?secret=#{secret}&issuer=#{ERB::Util.url_encode("#{title} (test)")}",
                 VueScaffold::Authenticator.otp_uri(@user.login, secret)
    setting('session_mfa_required', 3)
    assert_equal :required, @auth.turn_off_own_otp(@user.reload, code(secret))
    setting('session_mfa_required', 0)
    assert_equal :invalid, @auth.turn_off_own_otp(@user.reload, '000000')
    travel(31.seconds) { assert_equal :ok, @auth.turn_off_own_otp(@user.reload, code(secret)) }   # (a code not used before)
    assert_empty @user.reload.tokens['otp'].to_s
    assert VueScaffold::Audit.exists?(item_id: @user.id, message: 'otp_disabled')
    assert_equal :off, @auth.turn_off_own_otp(@user, '123456')
  end

  test "connecting an account starts only after a recent sign-in or confirmation, from the session's own token" do
    saved = VueScaffold.config.sso
    VueScaffold.config.sso = { 'idp' => VueScaffold::SSO::OpenIDConnect.new(issuer: 'https://idp.example.test', client_id: 'c', client_secret: 's') }
    assert_nil @auth.own_sso_link_path('idp', return_to: '/app')
    @auth.confirmed!
    path = @auth.own_sso_link_path('idp', return_to: '/app')
    query = Rack::Utils.parse_query(URI(path).query)
    assert_equal [ '1', 'idp', '/app' ], query.values_at('link', 'provider', 'return_to')
    assert VueScaffold::Authenticator.step_token?(@controller.session, query['step'])
    assert_nil @auth.own_sso_link_path('nope')
  ensure
    VueScaffold.config.sso = saved
  end
end
