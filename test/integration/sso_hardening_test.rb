require 'test_helper'

# Single sign-on and sign-in edge cases from the review of the identities
# work: an abandoned connect, a provider naming another's issuer, logins
# without a password, kiosk users, single-factor "amr" values, and who may
# list a user's sign-in methods.
class SsoHardeningTest < ScaffoldTestCase
  ISSUER = 'https://idp.example.test'
  CLIENT_ID = 'admin-app'
  KEY = OpenSSL::PKey::RSA.generate(2048)
  JWK = JWT::JWK.new(KEY, kid: 'key-1')

  setup do
    @saved = [ VueScaffold.config.sso, VueScaffold.config.sso_user, VueScaffold.config.sso_signup, VueScaffold.config.sso_link_email ]
    VueScaffold.config.sso_link_email = nil
    VueScaffold.config.sso_user = nil
    VueScaffold.config.sso_signup = false
    discovery = { issuer: ISSUER, authorization_endpoint: "#{ISSUER}/authorize", token_endpoint: "#{ISSUER}/token",
                  jwks_uri: "#{ISSUER}/jwks", id_token_signing_alg_values_supported: [ 'RS256' ],
                  token_endpoint_auth_methods_supported: %w[client_secret_basic] }
    stub_request(:get, "#{ISSUER}/.well-known/openid-configuration").to_return { { status: 200, body: discovery.to_json } }
    stub_request(:get, "#{ISSUER}/jwks").to_return { { status: 200, body: JWT::JWK::Set.new([ JWK ]).export.to_json } }
    stub_request(:post, "#{ISSUER}/token").to_return do
      { status: 200, body: { access_token: 'at', token_type: 'Bearer', id_token: id_token }.to_json, headers: { 'Content-Type' => 'application/json' } }
    end
    @claims = {}
    VueScaffold.config.sso = VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret')
  end

  teardown do
    VueScaffold.config.sso, VueScaffold.config.sso_user, VueScaffold.config.sso_signup, VueScaffold.config.sso_link_email = @saved
  end

  def user = data.member

  def id_token
    now = Time.now.to_i
    payload = { iss: ISSUER, aud: CLIENT_ID, sub: 'subject-1', email: user.email, email_verified: true, name: 'X',
                nonce: @authorize['nonce'], iat: now, exp: now + 300 }.merge(@claims).compact
    JWT.encode(payload, JWK.signing_key, 'RS256', kid: JWK[:kid])
  end

  # the login dialog's popup (no link)
  def start(params = {})
    get '/en/sessions/sso', params: params
    assert_response :redirect
    @authorize = Rack::Utils.parse_query(URI(response.location).query)
  end

  def callback(params = {})
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }.merge(params).compact, headers: { 'Accept' => 'text/html' }
    response.body[/vsSso: "(\w+)"/, 1]
  end

  # the sign-in pages' flow, from the profile's Connect (link: 1) or not
  def start_page(params = {})
    params = { step: step_token }.merge(params) if (params[:link] || params[:confirm]) && !params.key?(:step)
    get '/en/login/sso', params: params
    @authorize = Rack::Utils.parse_query(URI(response.location).query) if response.location.to_s.start_with?(ISSUER)
  end

  def callback_page = get('/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' })

  # A provider of the earlier interface (or any custom one) reporting the iss
  # it likes.
  class PartnerLegacy
    Token = Struct.new(:params)
    attr_accessor :iss, :sub
    def authorize_url(_request) = 'https://partner.example/authorize?client_id=abc'
    def token(_code, _request) = Token.new({ 'id_token' => JWT.encode({ iss: iss, sub: sub, exp: 5.minutes.from_now.to_i }, nil, 'none') })
  end

  test "an abandoned connect leaves nothing behind: a later sign-in in that browser links nobody's account to the user" do
    sign_in(user)
    start_page(link: 1)                                                        # the user starts connecting, gives up at the provider
    travel 30.minutes do
      scaffold(:get, '/en/projects')                                           # still signed in, not recently
      @claims = { sub: 'walk-up-sub', email: 'walk-up@example.org' }
      start                                                                    # someone at the screen signs in through the popup
      callback                                                                 # a sign-in (nobody has that account), not a connect
      assert_nil flash[:notice]                                                # (no "connected")
      assert_empty VueScaffold::Identity.where(user_id: user.id)
    end
  end

  test 'an abandoned connect and a timed-out session: the next single sign-on signs in at the first try' do
    sign_in(user)
    start_page(link: 1)
    VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'subject-1')
    travel(VueScaffold::Security.timeout + 5.minutes) do
      get '/en/projects'                                                       # timed out: signed out
      assert_nil session[:user_id]
      start_page
      callback_page
      assert_equal user.id, session[:user_id]
    end
  end

  test 'a connect answers for the user who started it, signed in recently, and expires with its attempt' do
    sign_in(user)
    start_page(link: 1)
    @claims = { sub: 'own-sub' }
    callback_page
    assert_equal [ 'own-sub' ], VueScaffold::Identity.where(user_id: user.id).pluck(:subject)
  end

  test "a provider declaring no issuer can't sign in as the users of another provider's issuer" do
    VueScaffold::Identity.create!(user: data.admin, issuer: ISSUER, subject: 'admin-corp-sub', provider: 'corp')
    partner = PartnerLegacy.new
    partner.iss = ISSUER                                                       # another provider's issuer
    partner.sub = 'admin-corp-sub'
    VueScaffold.config.sso = { 'corp' => VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret'),
                               'partner' => partner }
    start(provider: 'partner')
    assert_not_equal 'ok', callback
    assert_nil session[:user_id]
    VueScaffold.config.sso_signup = true                                       # nor sign up as a new user with it
    start(provider: 'partner')
    callback
    assert_equal 1, VueScaffold::Identity.where(subject: 'admin-corp-sub').count
  end

  test "a provider declaring no issuer signs in the users it linked itself, and not another's of the same issuer" do
    partner = PartnerLegacy.new
    partner.iss = 'https://partner.example'
    partner.sub = 'p-1'
    VueScaffold.config.sso = { 'corp' => VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret'),
                               'partner' => partner, 'partner2' => PartnerLegacy.new.tap { |p| p.iss = 'https://partner.example'; p.sub = 'p-1' } }
    VueScaffold::Identity.create!(user: user, issuer: 'https://partner.example', subject: 'p-1', provider: 'partner')
    start(provider: 'partner')
    assert_equal 'ok', callback
    assert_equal user.id, session[:user_id]
    reset!
    start(provider: 'partner2')
    assert_not_equal 'ok', callback
  end

  test 'a login without a password (single sign-on only) is answered as an unknown login, locking alike' do
    sso_only = VueScaffold::User.create!(login: 'ssoonly', name: 'S', email: 'ssoonly@example.org', enabled: true, password: 'x' * 12)
    sso_only.update_columns(password_digest: nil)
    answers = ->(login) do
      (VueScaffold::Security.lockout_attempts + 2).times.map do
        post '/en/sessions', params: { login: login, password: 'wrong-password' }, as: :json
        response.status
      end
    end
    assert_equal answers.call('nobody-here'), answers.call('ssoonly')
    assert_equal 423, response.status
  end

  test 'a kiosk (immutable) user connects no single sign-on account' do
    kiosk = VueScaffold::User.create!(login: 'kiosk', name: 'K', email: 'kiosk@example.org', enabled: true, immutable: true, password: GemData::PASSWORD)
    sign_in(kiosk)
    start_page(link: 1)
    assert_nil @authorize                                                      # not sent to the provider
    assert_empty VueScaffold::Identity.where(user_id: kiosk.id)
  end

  test 'a kiosk (immutable) user signs in with its password only: not with an account linked to it, nor by email, nor an app\'s sso_user' do
    kiosk = VueScaffold::User.create!(login: 'kiosk', name: 'K', email: 'kiosk@example.org', enabled: true, immutable: true, password: GemData::PASSWORD)
    VueScaffold::Identity.create!(user: kiosk, issuer: ISSUER, subject: 'subject-1')
    start
    assert_equal 'unknown', callback
    assert_nil session[:user_id]
    VueScaffold::Identity.where(user_id: kiosk.id).delete_all
    VueScaffold.config.sso_link_email = 'email'
    @claims = { email: 'kiosk@example.org' }
    start
    assert_not_equal 'ok', callback
    assert_empty VueScaffold::Identity.where(user_id: kiosk.id)
    VueScaffold.config.sso_user = ->(_claims, _request) { kiosk }
    start
    assert_equal 'unknown', callback
    assert_nil session[:user_id]
  end

  test 'a one-time code alone at the provider (amr otp) is no second factor: the local one-time password is asked' do
    assert_not VueScaffold::SSO.second_factor?('amr' => [ 'otp' ])
    assert VueScaffold::SSO.second_factor?('amr' => %w[pwd otp mfa])
  end

  test "a member lists only their own sign-in methods, also nested under a group mate's user" do
    mate = user_named('mate')
    VueScaffold::Membership.create!(user: mate, group: data[:group], enabled: true)
    theirs = VueScaffold::Identity.create!(user: mate, issuer: ISSUER, subject: 'mate-sub', email: 'mate-private@example.org')
    mine = VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'member-sub')
    as(user)
    assert mate.authorized_for?(user.reload)                                   # (the mate's user they may read)
    nested = scaffold(:get, '/en/identities', { _nesting_: { parent: 'VueScaffold::User', parent_id: mate.id, association: 'identities' }.to_json })
    assert_equal 200, nested.status
    assert_empty items(nested)
    own = scaffold(:get, '/en/identities', { _nesting_: { parent: 'VueScaffold::User', parent_id: user.id, association: 'identities' }.to_json })
    assert_equal [ mine.id ], items(own).map { |item| item['id'] }
    assert VueScaffold::Identity.exists?(theirs.id)
  end

  test "a manager lists none of their members' sign-in methods" do
    manager = user_named('mgr')
    VueScaffold::Membership.create!(user: manager, group: data[:group], role: VueScaffold::Membership::MANAGER, enabled: true)
    VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'member-sub')
    as(manager)
    nested = scaffold(:get, '/en/identities', { _nesting_: { parent: 'VueScaffold::User', parent_id: user.id, association: 'identities' }.to_json })
    assert_equal 200, nested.status
    assert_empty items(nested)
  end

  test "Sign-in methods, its own screen: an admin finds anyone's (searched by email or subject) and removes it; a member sees only their own" do
    mate = user_named('mate')
    theirs = VueScaffold::Identity.create!(user: mate, issuer: ISSUER, subject: 'mate-sub', provider: 'corp', email: 'mate@corp.example')
    mine = VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'member-sub', provider: 'corp')
    assert_equal 'security.sessions', VueScaffold::Identity.vs_config.dig(:menu, :parent)
    as(data.admin)
    all = scaffold(:get, '/en/identities')
    assert_equal 200, all.status
    assert_equal [ mine.id, theirs.id ].sort, items(all).map { |item| item['id'] }.sort
    found = scaffold(:get, '/en/identities', { _searching_: { text: 'mate@corp' }.to_json })
    assert_equal [ theirs.id ], items(found).map { |item| item['id'] }
    found = scaffold(:get, '/en/identities', { _searching_: { text: 'member-sub' }.to_json })
    assert_equal [ mine.id ], items(found).map { |item| item['id'] }
    assert_equal 200, scaffold(:delete, "/en/identities/#{theirs.id}", { lock_version: theirs.reload.lock_version }).status
    assert_not VueScaffold::Identity.exists?(theirs.id)
    as(user)
    assert_equal [ mine.id ], items(scaffold(:get, '/en/identities')).map { |item| item['id'] }
  end

  def user_named(login) = VueScaffold::User.create!(login: login, name: login.capitalize, email: "#{login}@example.org", enabled: true, password: GemData::PASSWORD)
end
