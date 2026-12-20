require 'test_helper'

# Single sign-on (VueScaffold::SSO) against a fake OpenID Connect provider:
# discovery, JWKS and the token endpoint are stubbed, ID tokens are signed
# with a key made here.
class SsoTest < ScaffoldTestCase
  ISSUER = 'https://idp.example.test'
  CLIENT_ID = 'admin-app'
  KEY = OpenSSL::PKey::RSA.generate(2048)
  JWK = JWT::JWK.new(KEY, kid: 'key-1')

  setup do
    @saved = [ VueScaffold.config.sso, VueScaffold.config.sso_user, VueScaffold.config.sso_signup, VueScaffold.config.sso_accept_unverified_email, VueScaffold.config.sso_link_email ]
    VueScaffold.config.sso_link_email = :email # (these tests' users exist before single sign-on: linked by their email)
    VueScaffold.config.sso = VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret')
    VueScaffold.config.sso_user = nil
    VueScaffold.config.sso_signup = false
    @discovery = { issuer: ISSUER, authorization_endpoint: "#{ISSUER}/authorize", token_endpoint: "#{ISSUER}/token",
                   jwks_uri: "#{ISSUER}/jwks", id_token_signing_alg_values_supported: [ 'RS256' ],
                   token_endpoint_auth_methods_supported: %w[client_secret_basic client_secret_post] }
    stub_request(:get, "#{ISSUER}/.well-known/openid-configuration").to_return { { status: 200, body: @discovery.to_json } }
    @jwks = [ JWK ]
    stub_request(:get, "#{ISSUER}/jwks").to_return { { status: 200, body: JWT::JWK::Set.new(@jwks).export.to_json } }
    @claims = {}
    @key = JWK
    @token_requests = []
    stub_request(:post, "#{ISSUER}/token").to_return do |request|
      @token_requests << request
      { status: 200, body: { access_token: 'at', token_type: 'Bearer', id_token: id_token }.to_json, headers: { 'Content-Type' => 'application/json' } }
    end
  end

  teardown do
    VueScaffold.config.sso, VueScaffold.config.sso_user, VueScaffold.config.sso_signup, VueScaffold.config.sso_accept_unverified_email, VueScaffold.config.sso_link_email = @saved
  end

  def user = data.member

  def id_token
    now = Time.now.to_i
    payload = { iss: ISSUER, aud: CLIENT_ID, sub: 'subject-1', email: user.email, email_verified: true, name: 'Lis Master',
                nonce: @authorize['nonce'], iat: now, exp: now + 300 }.merge(@claims).compact
    @key.is_a?(JWT::JWK::RSA) ? JWT.encode(payload, @key.signing_key, 'RS256', kid: @key[:kid]) : @key.call(payload)
  end

  # The login dialog's popup: /sessions/sso redirects to the provider.
  def start(params = {})
    get '/en/sessions/sso', params: params
    assert_response :redirect
    uri = URI(response.location)
    @authorize = Rack::Utils.parse_query(uri.query).merge('_url_' => "#{uri.scheme}://#{uri.host}#{uri.path}")
  end

  # The provider sends the browser back; the popup page reports the result.
  def callback(params = {})
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }.merge(params).compact, headers: { 'Accept' => 'text/html' }
    assert_response :ok
    response.body[/vsSso: "(\w+)"/, 1]
  end

  def signed_in? = scaffold(:get, '/en/projects').status == 200

  test 'the login dialog starts at /sessions/sso, which sends the browser to the provider with state, nonce and PKCE' do
    get '/en/projects'
    assert_select 'meta[name=?][content=?]', 'vs-session-sso', [ { key: 'sso', url: '/en/sessions/sso', label: 'Connect with single sign-on' } ].to_json
    start
    assert_equal "#{ISSUER}/authorize", @authorize['_url_']
    assert_equal [ 'code', CLIENT_ID, 'http://www.example.com/sessions/authorize', 'openid email profile', 'S256' ],
                 @authorize.values_at('response_type', 'client_id', 'redirect_uri', 'scope', 'code_challenge_method')
    assert @authorize['state'].length >= 40 && @authorize['nonce'].length >= 40
    assert_nil @authorize['prompt']
    start(prompt: 'login') # after a failed attempt the dialog asks for a fresh login
    assert_equal 'login', @authorize['prompt']
    start(prompt: 'anything')
    assert_nil @authorize['prompt']
  end

  # The sign-in pages (LoginsController#sso): the whole page goes to the
  # provider, and comes back to the page that sent the user to sign in.
  def start_page(params = {})
    params = { step: step_token }.merge(params) if (params[:link] || params[:confirm]) && !params.key?(:step)
    get '/en/login/sso', params: params
    assert_response :redirect
    uri = URI(response.location)
    @authorize = Rack::Utils.parse_query(uri.query).merge('_url_' => "#{uri.scheme}://#{uri.host}#{uri.path}")
  end

  test 'from the sign-in pages: the page goes to the provider and back to the page, not to a popup' do
    get '/en/login'
    assert_select 'a[href=?]', '/en/login/sso'
    get '/secret'
    start_page
    assert_equal "#{ISSUER}/authorize", @authorize['_url_']
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_redirected_to '/secret'
    follow_redirect!
    assert_equal "secret #{user.login}", response.body
  end

  test 'a single sign-on from the sign-in pages that fails: back to the sign-in page, saying why' do
    start_page
    get '/en/sessions/authorize', params: { state: 'someone-elses-state', code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_redirected_to '/en/login'
    follow_redirect!
    assert_select '.vs-alert', 'Single sign-on failed. Please try again.'
    start # the dialog's popup still reports to the dialog
    assert_equal 'failed', callback(state: 'another-state')
  end

  test "started from an app's own sign-in (failure_to): back there with why when it doesn't sign in; signed in, to return_to" do
    VueScaffold.config.sso_link_email = nil # (an account of no user here: unknown)
    start_page(return_to: '/app', failure_to: '/app?x=1')
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_redirected_to '/app?x=1&sso_error=unknown'
    assert_not signed_in?
    VueScaffold.config.sso_link_email = :email
    start_page(return_to: '/app', failure_to: 'https://elsewhere.example/') # (not a path of this site: ignored)
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_redirected_to '/app'
  end

  # mail.dhamma.org's sign-in page started, its window closed; then the
  # admin's dialog: its popup answered back in the popup (to the dialog),
  # never sent on to that abandoned page's destination (the mail client)
  test "a sign-in page's attempt abandoned, then the dialog's popup: the popup answers the dialog, not the page's destination" do
    start_page(return_to: '/mail', failure_to: '/mail')                                   # (the page's: its window closed at the provider)
    start                                                                                  # (then the admin dialog's popup)
    assert_equal 'ok', callback
    assert signed_in?
  end

  # ---- an app's frontend with its own behaviour (vs_sso) ----

  test "a frontend's sign-in: its links name it; its own behaviour applies (no linking by email); the defaults elsewhere" do
    get '/frontend'
    link = JSON.parse(response.body).sole
    query = Rack::Utils.parse_query(URI(link['href']).query)
    assert_equal [ 'frontend_pages', '/frontend', '/frontend' ], query.values_at('frontend', 'return_to', 'failure_to')
    get '/frontend', params: { failure_to: '/frontend' }
    assert_equal [ '/frontend?in=1', '/frontend' ], Rack::Utils.parse_query(URI(JSON.parse(response.body).sole['href']).query).values_at('return_to', 'failure_to')
    start_page(frontend: 'frontend_pages', return_to: '/frontend', failure_to: '/frontend')
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code', frontend: 'nope' }, headers: { 'Accept' => 'text/html' } # (the callback's own params: never read)
    assert_redirected_to '/frontend?sso_error=unknown'                         # (the user's email matches, but this frontend never links by it)
    assert_empty subjects(user)
    start_page                                                                 # from the gem's pages: the defaults (linked by its email)
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_equal [ [ ISSUER, 'subject-1' ] ], subjects(user)
  end

  test 'a frontend that is not one (unknown, or a controller not declaring vs_sso), or a provider it does not show: refused' do
    %w[nope projects ../secret Kernel].each do |name|
      get '/en/login/sso', params: { frontend: name, failure_to: '/frontend' }
      assert_redirected_to '/frontend?sso_error=failed', name
    end
    VueScaffold.config.sso = { 'one' => VueScaffold.config.sso, 'two' => VueScaffold::SSO::OpenIDConnect.new(issuer: 'https://two.example.test', client_id: 'c', client_secret: 's') }
    FrontendPagesController.vs_sso providers: %w[one], link_email: false, signup: false
    get '/frontend'
    assert_equal [ 'one' ], JSON.parse(response.body).map { |p| p['key'] }
    get '/en/login/sso', params: { frontend: 'frontend_pages', provider: 'two', failure_to: '/frontend' }
    assert_redirected_to '/frontend?sso_error=failed'
  ensure
    FrontendPagesController.vs_sso link_email: false, signup: false
  end

  test 'vs_sso only tightens the defaults' do
    assert_raises(ArgumentError) { Class.new(ActionController::Base) { include VueScaffold::Authentication; vs_sso signup: true } }
    assert_raises(ArgumentError) { Class.new(ActionController::Base) { include VueScaffold::Authentication; vs_sso link_email: :email } }
    assert_equal [], VueScaffold::SSO.frontend_provider_keys({ providers: %w[nope] }) # (one this server hasn't: not shown)
  end

  test "the audit says which provider signed someone in, or made them: its name as it was then, fixed (none named: SSO; an older entry: SSO)" do
    VueScaffold.config.sso_signup = true
    VueScaffold.config.sso_link_email = nil
    @claims = { email: 'someone.new@example.org' }
    start
    assert_equal 'ok', callback
    made = VueScaffold::User.find_by!(login: 'someone.new')
    login = VueScaffold::Audit.unscoped.find_by!(item_id: made.id, message: 'login_sso')
    created = VueScaffold::Audit.unscoped.find_by!(item_id: made.id, message: 'new_user_sso')
    assert_equal [ { 'provider' => 'SSO', 'provider_key' => 'sso' } ] * 2, [ login.meta, created.meta ]
    made_by = VueScaffold::Audit.unscoped.where(event: 'created', item_type: %w[VueScaffold::User VueScaffold::Identity]).where(item_id: [ made.id, made.identities.sole.id ]).pluck(:operator)
    assert_equal [ 'someone.new' ] * 2, made_by # (the person signing up made them: never Anonymous)
    assert_equal 'Login via single sign-on (SSO)', VueScaffold::Audit.message_text(login)
    VueScaffold.config.sso = { 'corp' => VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret', label: 'Corp ID') }
    assert_equal({ 'provider' => 'Corp ID', 'provider_key' => 'corp' }, VueScaffold::SSO.audit_meta('corp'))
    assert_equal 'Login via single sign-on (SSO)', VueScaffold::Audit.message_text(login)      # (written then: unchanged by another provider, or label, now)
    login.update_columns(meta: nil)
    assert_equal 'Login via single sign-on (SSO)', VueScaffold::Audit.message_text(login)      # (an older entry)
    assert_nil VueScaffold::Audit.data[:message_meta]                                           # (used, then cleared with its message)
  end

  # ---- an empty user's account taken over (config.sso_adopt_empty_users) ----

  # a user made by a first sign-in (sso_signup): the account's, nothing else
  def signed_up_user
    VueScaffold.config.sso_link_email = nil
    VueScaffold.config.sso_signup = true
    @claims = { email: 'someone.new@example.org' }
    start
    assert_equal 'ok', callback
    reset!
    @claims = {}
    VueScaffold::User.find_by!(login: 'someone.new')
  end

  def connect(as)
    sign_in(as)
    get '/en/login/sso', params: { link: 1, step: step_token }
    @authorize = Rack::Utils.parse_query(URI(response.location).query)
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
  end

  test "connecting an account an empty user holds: refused unless taken over is on; then the account moves and the empty user goes" do
    saved = [ VueScaffold.config.sso_adopt_empty_users, VueScaffold.config.sso_user_empty ]
    empty = signed_up_user
    connect(user)
    assert_match 'already connected to another user', flash[:alert]          # (off: as before)
    assert VueScaffold::User.exists?(empty.id)
    VueScaffold.config.sso_adopt_empty_users = true
    VueScaffold.config.sso_user_empty = ->(_user) { false }                  # (the app's own check says no)
    connect(user)
    assert VueScaffold::User.exists?(empty.id)
    VueScaffold.config.sso_user_empty = nil
    connect(user)
    assert_equal 'Single sign-on connected: you can now sign in with it', flash[:notice]
    assert_not VueScaffold::User.exists?(empty.id)
    assert_equal [ [ ISSUER, 'subject-1' ] ], subjects(user)
    assert VueScaffold::Audit.unscoped.exists?(item_id: user.id, message: 'sso_adopted')
    reset!
    start
    assert_equal 'ok', callback                                                # signs the person in now
  ensure
    VueScaffold.config.sso_adopt_empty_users, VueScaffold.config.sso_user_empty = saved
  end

  test 'a user holding anything is not empty: a password, a membership, a row pointing at them, another account' do
    empty = signed_up_user
    identity = empty.identities.sole
    assert VueScaffold::SSO.empty_user?(empty, identity)
    group = data.records.values.find { |r| r.is_a?(VueScaffold::Group) } || VueScaffold::Group.first
    membership = VueScaffold.trusted_write { VueScaffold::Membership.create!(group: group, user: empty) }
    assert_not VueScaffold::SSO.empty_user?(empty.reload, identity)
    VueScaffold.trusted_write { membership.destroy! }
    comment = VueScaffold.trusted_write { VueScaffold::Comment.create!(user: empty, commentable: data.member, text: 'hi') } # (a row pointing at them: the scan)
    assert_not VueScaffold::SSO.empty_user?(empty.reload, identity)
    VueScaffold::Comment.unscoped.where(id: comment.id).delete_all
    assert VueScaffold::SSO.empty_user?(empty.reload, identity)
    VueScaffold::User.unscoped.where(id: empty.id).update_all(password_digest: BCrypt::Password.create('x' * 12))
    assert_not VueScaffold::SSO.empty_user?(empty.reload, identity)
  end

  test "each server's own providers from a file (config.sso_file, ERB): read when config.sso isn't set; a key it doesn't know refused" do
    saved = [ VueScaffold.config.sso, VueScaffold.config.sso_file ]
    dir = Dir.mktmpdir
    path = File.join(dir, 'sso.yml')
    File.write(path, <<~YAML)
      idp:
        issuer: #{ISSUER}/
        client_id: <%= 'from' + '-erb' %>
        client_secret: s3cret
        redirect_uri: https://%{host}/sessions/authorize
        label: sso_providers.idp
        link_email: email
        signup: false
      other:
        issuer: https://other.example.test
        client_id: c
        label: The Other One
    YAML
    VueScaffold.config.sso = nil
    VueScaffold.config.sso_file = path
    assert_equal %w[idp other], VueScaffold::SSO.providers.keys
    idp = VueScaffold::SSO.provider('idp')
    assert_equal [ ISSUER, 'from-erb', :'sso_providers.idp', :email, false ], [ idp.issuer, idp.client_id, idp.label, idp.link_email, idp.signup ]
    assert_equal 'https://mail.example.org/sessions/authorize', idp.redirect_uri(Struct.new(:host).new('mail.example.org'))
    assert_equal 'The Other One', VueScaffold::SSO.name('other')
    assert_equal false, VueScaffold::SSO.setting('idp', :signup)
    VueScaffold.config.sso = VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret')
    assert_equal [ VueScaffold::SSO::DEFAULT_KEY ], VueScaffold::SSO.providers.keys # (config.sso, when set, instead)
    VueScaffold.config.sso = nil
    File.write(path, "idp:\n  issuer: x\n  client_id: c\n  isuer: typo\n")
    error = assert_raises(ArgumentError) { VueScaffold::SSO.load_file(path) }
    assert_match 'isuer unknown', error.message
    VueScaffold.config.sso_file = File.join(dir, 'none.yml')
    assert_equal({}, VueScaffold::SSO.providers)                               # (no file: no single sign-on)
  ensure
    VueScaffold.config.sso, VueScaffold.config.sso_file = saved
    FileUtils.rm_rf(dir) if dir
  end

  test "a provider's keep_claims kept on the account it signs in with (an app finds the account by them), refreshed each time" do
    VueScaffold.config.sso = VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret', keep_claims: %w[oid])
    @claims = { oid: 'directory-id-1', tid: 'not-kept' }
    start
    assert_equal 'ok', callback
    assert_equal({ 'oid' => 'directory-id-1' }, VueScaffold::Identity.find_by!(subject: 'subject-1').data['claims'])
    reset!
    @claims = { oid: 'directory-id-2' }
    start
    assert_equal 'ok', callback
    assert_equal 'directory-id-2', VueScaffold::Identity.find_by!(subject: 'subject-1').data.dig('claims', 'oid')
  end

  test 'config.sso_identity_used: called with the account at each sign-in (its claims kept first, unchanged ones too); a failing hook never fails the sign-in' do
    VueScaffold.config.sso = VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret', keep_claims: %w[oid])
    used = []
    VueScaffold.config.sso_identity_used = ->(identity) { used << [ identity.subject, identity.data.dig('claims', 'oid') ] }
    @claims = { oid: 'directory-id-1' }
    2.times do
      start
      assert_equal 'ok', callback
      reset!
    end
    assert_equal [ [ 'subject-1', 'directory-id-1' ] ] * 2, used                    # (the second: its claims unchanged, called still)
    VueScaffold.config.sso_identity_used = ->(_identity) { raise 'the app failed' }
    start
    assert_equal 'ok', callback
    assert signed_in?
  ensure
    VueScaffold.config.sso_identity_used = nil
  end

  test 'without config.sso there is no single sign-on' do
    VueScaffold.config.sso = nil
    get '/en/projects'
    assert_select 'meta[name=?][content=?]', 'vs-session-sso', '[]'
    get '/en/sessions/sso'
    assert_response :not_found
  end

  test 'a sign-in: the code is exchanged with PKCE, the ID token verified, the user signed in' do
    start
    assert_not signed_in?
    assert_equal 'ok', callback
    assert signed_in?
    request = @token_requests.sole
    form = Rack::Utils.parse_query(request.body)
    assert_equal [ 'authorization_code', 'the-code', 'http://www.example.com/sessions/authorize' ], form.values_at('grant_type', 'code', 'redirect_uri')
    assert_equal @authorize['code_challenge'], Base64.urlsafe_encode64(Digest::SHA256.digest(form['code_verifier']), padding: false)
    assert_equal "Basic #{Base64.strict_encode64("#{CLIENT_ID}:s3cret")}", request.headers['Authorization']
    assert_equal %w[sso_linked login_sso], VueScaffold::Audit.where(item_type: 'VueScaffold::User', item_id: user.id, event: 'security').pluck(:message).sort.reverse # (linked by its email: config.sso_link_email)
    linked = VueScaffold::Audit.find_by!(item_type: 'VueScaffold::User', item_id: user.id, message: 'sso_linked')
    assert_equal 'Single sign-on connected (SSO)', VueScaffold::Audit.message_text(linked) # (which provider)
    made = VueScaffold::Audit.unscoped.find_by!(item_type: 'VueScaffold::Identity', event: 'created')
    assert_equal [ user.login ] * 2, [ made.operator, linked.operator ] # (made by the person signing in: never Anonymous)
  end

  test 'a callback the session did not start is refused (no login CSRF), and so is a replay' do
    start
    assert_equal 'failed', callback(state: 'someone-elses-state')
    assert_not signed_in?
    assert_empty @token_requests # the code is never redeemed
    start
    assert_equal 'ok', callback
    reset!                       # another browser, with a link carrying the same code and state
    assert_equal 'failed', callback
    assert_not signed_in?
  end

  test 'a state is good once, and for ten minutes' do
    start
    state = @authorize['state']
    travel 11.minutes
    assert_equal 'failed', callback(state: state)
    start
    assert_equal 'ok', callback
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json' }
    assert_equal 'failed', callback # used already
  end

  test 'ID tokens that do not check out are refused' do
    other_key = JWT::JWK.new(OpenSSL::PKey::RSA.generate(2048), kid: 'key-1')
    cases = {
      'another audience' => -> { @claims = { aud: 'someone-else' } },
      'another issuer' => -> { @claims = { iss: 'https://evil.example' } },
      'expired' => -> { @claims = { iat: 2.hours.ago.to_i, exp: 1.hour.ago.to_i } },
      'another nonce' => -> { @claims = { nonce: 'replayed' } },
      'no nonce' => -> { @claims = { nonce: nil } },
      'signed with another key' => -> { @key = other_key },
      'unsigned (alg none)' => -> { @key = ->(payload) { JWT.encode(payload, nil, 'none') } },
      'HMAC with the client secret' => -> { @key = ->(payload) { JWT.encode(payload, 's3cret', 'HS256') } },
      'several audiences, issued to another client' => -> { @claims = { aud: [ CLIENT_ID, 'other' ], azp: 'other' } }
    }
    cases.each do |name, setup|
      @claims = {}
      @key = JWK
      setup.call
      start
      assert_equal 'failed', callback, name
      assert_not signed_in?, name
    end
  end

  test 'a provider that rotates its signing key' do
    start
    assert_equal 'ok', callback
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json' }
    new_key = JWT::JWK.new(OpenSSL::PKey::RSA.generate(2048), kid: 'key-2')
    @jwks = [ JWK, new_key ]
    @key = new_key
    travel 2.minutes
    start
    assert_equal 'ok', callback # the unknown key id fetches the keys again
    assert_requested :get, "#{ISSUER}/jwks", times: 2
  end

  test 'refused at the provider' do
    start
    assert_equal 'noconsent', callback(code: nil, error: 'access_denied')
    assert_not signed_in?
  end

  test 'users are matched by email; unknown emails sign in only with sso_signup' do
    @claims = { email: 'New.Person@Example.org', name: 'New Person' }
    start
    assert_equal 'unknown', callback
    assert_nil VueScaffold::User.find_by(email: 'new.person@example.org')
    VueScaffold.config.sso_signup = true
    start
    assert_equal 'ok', callback
    created = VueScaffold::User.find_by!(email: 'new.person@example.org')
    assert_equal [ 'new.person', 'New Person' ], [ created.login, created.name ]
    assert_empty created.groups # no permissions until an admin adds them
    @claims = { email: user.email.upcase }
    start
    assert_equal 'ok', callback # case does not matter
  end

  test 'an email the provider marks unverified is not trusted' do
    @claims = { email_verified: false }
    start
    assert_equal 'unknown', callback
    assert_not signed_in?
  end

  test 'config.sso_email_claim: match users by another claim, or the first of several present' do
    @saved << VueScaffold.config.sso_email_claim
    # a provider with an email per account kind (email, office365_email, google_email, ...)
    @claims = { email: 'personal@elsewhere.example', office365_email: user.email.upcase }
    start
    assert_equal 'unknown', callback               # "email" by default: nobody has the personal address
    VueScaffold.config.sso_email_claim = 'office365_email'
    start
    assert_equal 'ok', callback
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json' }
    VueScaffold.config.sso_email_claim = %w[office365_email email]
    @claims = { office365_email: nil, email: user.email } # no office365_email: the next claim
    start
    assert_equal 'ok', callback
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json' }
    unlink!
    @claims = { office365_email: nil, email: user.email, email_verified: false } # email_verified speaks for "email" only
    start
    assert_equal 'unknown', callback
    @claims = { office365_email: user.email, email_verified: false }
    start
    assert_equal 'ok', callback
  ensure
    VueScaffold.config.sso_email_claim = @saved.pop
  end

  test 'a new user takes full_name when the provider has no name claim' do
    VueScaffold.config.sso_signup = true
    @claims = { email: 'vis.user@elsewhere.example', name: nil, full_name: 'Vis User' }
    start
    assert_equal 'ok', callback
    assert_equal 'Vis User', VueScaffold::User.find_by!(email: 'vis.user@elsewhere.example').name
  end

  test 'config.sso_user decides who signs in' do
    seen = nil
    VueScaffold.config.sso_user = ->(claims, request) { seen = [ claims['sub'], request.host ]; claims['email'].to_s.end_with?('@blocked.example') ? nil : VueScaffold::User.find_by(email: claims['email']) }
    start
    assert_equal 'ok', callback
    assert_equal [ 'subject-1', 'www.example.com' ], seen
    @claims = { email: 'someone@blocked.example' }
    start
    assert_equal 'unknown', callback
  end

  test 'a disabled user is refused' do
    user.update_columns(enabled: false)
    link!(user)                                                               # (linked; a disabled user is never linked by email)
    start
    assert_equal 'disabled', callback
    assert_not signed_in?
  end

  test 'the popup page only reports to this site, as data' do
    start
    callback(state: %q(x';alert(1)//</script>))
    assert_includes response.body, 'vsSso: "failed"'
    assert_includes response.body, '"http://www.example.com")'
    assert_not_includes response.body, 'alert(1)'
  end

  test 'a provider whose discovery document names another issuer does not start' do
    @discovery[:issuer] = 'https://evil.example'
    get '/en/sessions/sso'
    assert_response :ok
    assert_includes response.body, 'vsSso: "failed"'
  end

  # Providers written for the earlier interface: authorize_url(request) and
  # token(code, request).
  def unlink! = VueScaffold::Identity.where(user_id: user.id).delete_all
  def link!(who, issuer: ISSUER, subject: 'subject-1') = VueScaffold::Identity.create!(user: who, issuer: issuer, subject: subject)
  def subjects(who) = VueScaffold::Identity.where(user_id: who.id).order(:created_at).pluck(:issuer, :subject)

  def with_otp
    secret = ROTP::Base32.random
    user.reload.update_columns(tokens: user.tokens.merge('otp' => secret))
    secret
  end

  test "a user with a one-time password gives it after single sign-on, unless the provider asked for a second factor itself" do
    secret = with_otp
    start
    assert_equal 'otp_required', callback                                      # no amr: the provider asked for nothing more
    assert_not signed_in?
    post '/en/sessions/sso_code', params: { otp: '000000' }, as: :json
    assert_response 424                                                        # a wrong code
    post '/en/sessions/sso_code', params: { otp: ROTP::TOTP.new(secret).now }, as: :json
    assert_response :ok
    assert signed_in?
    assert_equal 'sso', VueScaffold::Audit.unscoped.find_by!(item_id: user.id, message: 'login_sso').meta['provider_key'] # (the provider, through the code step too)
    reset!
    @claims = { amr: %w[pwd mfa] }                                             # the provider's own second factor
    start
    assert_equal 'ok', callback
    assert signed_in?
  end

  test 'the code step waits only for a single sign-on that checked out, and not forever' do
    post '/en/sessions/sso_code', params: { otp: '123456' }, as: :json
    assert_response :request_timeout                                           # nothing waiting
    with_otp
    start
    assert_equal 'otp_required', callback
    travel 11.minutes do
      post '/en/sessions/sso_code', params: { otp: '123456' }, as: :json
      assert_response :request_timeout
    end
  end

  test 'from the sign-in pages, the code step is the pages\' own' do
    secret = with_otp
    start_page
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_redirected_to '/en/login/code'
    post '/en/login/code', params: { otp: ROTP::TOTP.new(secret).now }
    assert_response :see_other
    assert signed_in?
    assert VueScaffold::Audit.unscoped.exists?(item_id: user.id, message: 'login_sso')
  end

  test "an email the provider doesn't say is verified is refused, unless the site accepts unverified ones" do
    @claims = { email_verified: nil }
    start
    assert_equal 'unknown', callback
    VueScaffold.config.sso_accept_unverified_email = true                     # (a single-tenant issuer: Entra ID sends none)
    start
    assert_equal 'ok', callback
    reset!
    unlink!
    @claims = { email_verified: false }                                        # marked unverified: never
    start
    assert_equal 'unknown', callback
  end

  test 'nothing links an existing user automatically unless the site names a column; once linked, the email never matters again' do
    VueScaffold.config.sso_link_email = nil
    start
    assert_equal 'unknown', callback                                           # the email matches, nothing linked: refused
    assert_empty subjects(user)
    VueScaffold.config.sso_link_email = :email
    start
    assert_equal 'ok', callback                                                # linked by its email, this once
    assert_equal [ [ ISSUER, 'subject-1' ] ], subjects(user)
    reset!
    VueScaffold.config.sso_link_email = nil
    @claims = { email: 'changed@elsewhere.example' }                           # the provider's email changed: still them
    start
    assert_equal 'ok', callback
    reset!
    VueScaffold.config.sso_link_email = :email
    @claims = { sub: 'someone-else' }                                          # another account with their email: never theirs
    start
    assert_equal 'unknown', callback
  end

  test 'several users sharing the email: none is linked automatically' do
    twin = VueScaffold::User.create!(login: 'twin', name: 'Twin', email: user.email, password: GemData::PASSWORD, enabled: true) # (emails aren't unique)
    start
    assert_equal 'unknown', callback
    assert_empty subjects(user)
    assert_empty subjects(twin)
  end

  test 'a signed-in user connects their own account from the profile; an account already connected to another user is refused' do
    VueScaffold.config.sso_link_email = nil
    sign_in(user)
    buttons = scaffold(:get, '/en/users/profile').body.dig('_dialog_', 'buttons')
    assert_equal "/en/login/sso?link=1&step=#{step_token}", buttons.find { |b| b['href'] }&.dig('href') # (the session's token: no cross-site start)
    assert_equal 'sso-connect', buttons.find { |b| b['href'] }['kind']                     # (styled as a connect button, with its provider's icon when it has one)
    get '/en/login/sso', params: { link: 1, step: step_token }
    uri = URI(response.location)
    @authorize = Rack::Utils.parse_query(uri.query)
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_response :see_other
    assert_equal [ [ ISSUER, 'subject-1' ] ], subjects(user)
    assert VueScaffold::Audit.unscoped.exists?(item_id: user.id, message: 'sso_linked')
    assert_nil scaffold(:get, '/en/users/profile').body.dig('_dialog_', 'buttons').find { |b| b['href'] } # (connected: no button)
    reset!
    start
    assert_equal 'ok', callback                                                # signs in by it now
    reset!
    sign_in(data.admin)                                                        # another user tries to take the same account
    get '/en/login/sso', params: { link: 1, step: step_token }
    @authorize = Rack::Utils.parse_query(URI(response.location).query)
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_equal 'That single sign-on account is already connected to another user: ask an administrator to disconnect it there', flash[:alert]
    assert_empty subjects(data.admin)
    assert_equal [ [ ISSUER, 'subject-1' ] ], subjects(user)
  end

  test 'connecting needs a signed-in user' do
    get '/en/login/sso', params: { link: 1, step: 'any' }
    assert_redirected_to '/en/login'
  end

  test "a user disconnects their own accounts from the profile, never their last way in; site admins remove any; its sessions end" do
    identity = link!(user)
    sign_in(data.admin)
    assert_not_equal 200, scaffold(:put, "/en/users/#{user.id}/sso_unlink", { identity: identity.id }).status # (the profile's: the user's own)
    reset!
    start
    assert_equal 'ok', callback                                                # a session signed in with it
    sso_session = ActiveRecord::SessionStore::Session.where("data->>'vs_identity_id' = ?", identity.id.to_s).count
    assert_equal 1, sso_session
    user.reload.update_columns(password_digest: nil)                           # no password: it's their last way in
    button = scaffold(:get, '/en/users/profile').body.dig('_dialog_', 'buttons').find { |b| b['request'] }
    assert_nil button                                                          # (not offered)
    assert_not_equal 200, scaffold(:put, "/en/users/#{user.id}/sso_unlink", { identity: identity.id }).status
    other = link!(user, issuer: 'https://personal.example', subject: 'p-1')    # an account of a provider no longer configured: no way in
    assert_nil scaffold(:get, '/en/users/profile').body.dig('_dialog_', 'buttons').find { |b| b['request'] && b['params']['identity'] == identity.id }
    assert_not_equal 200, scaffold(:put, "/en/users/#{user.id}/sso_unlink", { identity: identity.id }).status
    VueScaffold.config.sso = { 'sso' => VueScaffold.config.sso, 'personal' => VueScaffold::SSO::OpenIDConnect.new(issuer: 'https://personal.example', client_id: CLIENT_ID, client_secret: 's3cret') }
    button = scaffold(:get, '/en/users/profile').body.dig('_dialog_', 'buttons').find { |b| b['request'] && b['params']['identity'] == identity.id }
    assert button
    assert_emails(1) { perform_enqueued_jobs { assert_equal 200, scaffold(:put, button['url'], button['params']).status } } # (and the user hears of it)
    assert_not VueScaffold::Identity.exists?(identity.id)
    assert_equal 0, ActiveRecord::SessionStore::Session.where("data->>'vs_identity_id' = ?", identity.id.to_s).count
    as(data.admin)
    assert_equal 200, scaffold(:delete, "/en/identities/#{other.id}", { lock_version: other.reload.lock_version }).status
    assert_empty subjects(user)
  end

  test 'a user connects accounts of several providers; one per provider' do
    second_provider!
    VueScaffold.config.sso_link_email = nil
    sign_in(user)
    buttons = scaffold(:get, '/en/users/profile').body.dig('_dialog_', 'buttons').filter_map { |b| b['href'] }
    assert_equal [ "/en/login/sso?link=1&provider=corp&step=#{step_token}", "/en/login/sso?link=1&provider=other&step=#{step_token}" ], buttons
    [ [ 'corp', ISSUER, 'work-1' ], [ 'other', OTHER, 'personal-1' ] ].each do |key, issuer, subject|
      @claims = { iss: issuer, sub: subject }
      get '/en/login/sso', params: { link: 1, step: step_token, provider: key }
      @authorize = Rack::Utils.parse_query(URI(response.location).query)
      get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    end
    assert_equal [ [ ISSUER, 'work-1' ], [ OTHER, 'personal-1' ] ], subjects(user)
    @claims = { iss: OTHER, sub: 'personal-2' }                                # a second account of the same provider
    get '/en/login/sso', params: { link: 1, step: step_token, provider: 'other' }
    @authorize = Rack::Utils.parse_query(URI(response.location).query)
    get '/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' }
    assert_equal 'You already have an account of that provider connected: disconnect it first', flash[:alert]
    reset!
    [ [ 'corp', ISSUER, 'work-1' ], [ 'other', OTHER, 'personal-1' ] ].each do |key, issuer, subject|
      @claims = { iss: issuer, sub: subject }
      start(provider: key)
      assert_equal 'ok', callback                                              # either signs them in
      reset!
    end
  end

  # the sign-in pages' flow (Connect, or Confirm it's you through a provider): to the provider and back
  def page_sso(params)
    params = { step: step_token }.merge(params) if (params[:link] || params[:confirm]) && !params.key?(:step)
    get '/en/login/sso', params: params
    assert_response :redirect
    uri = URI(response.location)
    @authorize = Rack::Utils.parse_query(uri.query) if response.location.start_with?(ISSUER)
    response.location
  end

  def page_callback = get('/en/sessions/authorize', params: { state: @authorize['state'], code: 'the-code' }, headers: { 'Accept' => 'text/html' })

  def confirm(values = {}) = post('/en/sessions/confirm', params: values, as: :json)

  test "connecting asks a recent sign-in or confirmation: after a while, back to the page, signed in still" do
    sign_in(user)
    travel 11.minutes do
      page_sso(link: 1, return_to: '/en/projects')
      assert_redirected_to '/en/projects'
      assert_equal "To connect a sign-in method, confirm it's you first", flash[:alert]
      assert signed_in?
    end
  end

  test "Confirm it's you with the password: then the connect goes on, nobody signed out" do
    sign_in(user)
    travel 11.minutes do
      confirm(target: '/en/login/sso?link=1')
      assert_equal false, response.parsed_body['confirmed']
      dialog = response.parsed_body['dialog']
      assert dialog['password']
      assert_equal "Confirm it's you", dialog['label']
      confirm(password: 'wrong-password')
      assert_response :forbidden
      assert_equal 'The password is wrong', response.parsed_body['error']
      assert_equal 1, user.reload.counters['password_attempts']                # (counted towards the lockout)
      confirm(password: GemData::PASSWORD)
      assert_response :ok
      assert response.parsed_body['confirmed']
      confirm
      assert response.parsed_body['confirmed']                                 # (for the next 10 minutes)
      @claims = { sub: 'new-account' }
      assert page_sso(link: 1).start_with?(ISSUER)                             # on to the provider
      page_callback
      assert_equal [ 'new-account' ], subjects(user).map(&:last)
      assert signed_in?
    end
  end

  test "Confirm it's you is refused at the lockout, and to nobody signed in, a simulation or a kiosk user" do
    confirm(password: 'x')
    assert_response :forbidden
    sign_in(user)
    travel 11.minutes do
      VueScaffold::User.where(id: user.id).update_all(timestamps: user.timestamps.merge('locked' => Time.now.to_i))
      confirm(password: GemData::PASSWORD)
      assert_response :locked
    end
    reset!
    sign_in(data.admin)
    scaffold(:get, "/en/users/#{data.member.id}/simulate")
    confirm(password: GemData::PASSWORD)
    assert_response :forbidden
    reset!
    sign_in(VueScaffold::User.create!(login: 'kiosk', name: 'K', email: 'kiosk@example.org', enabled: true, immutable: true, password: GemData::PASSWORD))
    confirm(password: GemData::PASSWORD)
    assert_response :forbidden
  end

  test "Confirm it's you without a password: through an account connected before, then on to the page; another account changes nothing" do
    sign_in(user)
    VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'subject-1', provider: 'sso')
    VueScaffold::User.where(id: user.id).update_all(password_digest: nil)
    travel 11.minutes do
      confirm(target: '/en/projects')
      dialog = response.parsed_body['dialog']
      assert_not dialog['password']
      href = dialog['providers'].first['href']
      assert_includes href, 'confirm=1'
      assert page_sso(Rack::Utils.parse_query(URI(href).query)).start_with?(ISSUER)
      @claims = { sub: 'someone-else' }
      page_callback
      assert_redirected_to '/en/projects'
      assert_equal "That account isn't connected to you: nothing changed", flash[:alert]
      confirm
      assert_equal false, response.parsed_body['confirmed']
      page_sso(confirm: 1, return_to: '/en/projects')
      @claims = {}
      page_callback                                                            # their own account
      assert_redirected_to '/en/projects'
      assert signed_in?
      confirm
      assert response.parsed_body['confirmed']
    end
  end

  test "Confirm it's you, then a connect: through an account connected before, the connect follows" do
    sign_in(user)
    VueScaffold::User.where(id: user.id).update_all(password_digest: nil)     # (single sign-on only)
    VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'subject-1', provider: 'sso')
    travel 11.minutes do
      connect = "/en/login/sso?link=1&step=#{step_token}&return_to=%2Fen%2Fprojects"
      page_sso(confirm: 1, return_to: connect)
      assert_equal 'login', @authorize['prompt']                               # (a fresh sign-in at the provider, max_age 0)
      assert_equal '0', @authorize['max_age']
      page_callback
      assert_redirected_to connect                                             # (the connect, now confirmed)
    end
  end

  test "Confirm it's you through a provider: a sign-in at the provider older than the attempt changes nothing" do
    sign_in(user)
    VueScaffold::User.where(id: user.id).update_all(password_digest: nil)
    VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'subject-1', provider: 'sso')
    travel 11.minutes do
      @claims = { auth_time: 1.hour.ago.to_i }                                 # (a provider session left open)
      page_sso(confirm: 1, return_to: '/en/projects')
      page_callback
      assert_equal "The provider didn't ask you to sign in again: nothing changed. Try again.", flash[:alert]
      confirm
      assert_equal false, response.parsed_body['confirmed']
    end
  end

  test 'a user with a password confirms with it, or (not remembering it) through a connected provider: both offered' do
    sign_in(user)
    VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'subject-1', provider: 'sso')
    travel 11.minutes do
      confirm(target: '/en/projects')
      assert response.parsed_body.dig('dialog', 'password')
      assert_equal 1, response.parsed_body.dig('dialog', 'providers').size
      assert page_sso(confirm: 1, return_to: '/en/projects').start_with?(ISSUER)        # (the provider's page)
    end
  end

  test 'a connect or a confirmation from another site (no session token) never starts' do
    sign_in(user)
    VueScaffold::User.where(id: user.id).update_all(password_digest: nil)
    VueScaffold::Identity.create!(user: user, issuer: ISSUER, subject: 'subject-1', provider: 'sso')
    assert_not page_sso(link: 1, step: 'guessed').start_with?(ISSUER)
    assert_not page_sso(confirm: 1, step: nil, return_to: '/en/login/sso?link=1').start_with?(ISSUER)
    assert page_sso(link: 1).start_with?(ISSUER)                               # (from the profile: its token)
  end

  test 'a right confirmation password clears the wrong ones counted before' do
    sign_in(user)
    travel 11.minutes do
      confirm(password: 'wrong-password')
      assert_equal 1, user.reload.counters['password_attempts']
      confirm(password: GemData::PASSWORD)
      assert_equal 0, user.reload.counters['password_attempts']
    end
  end

  test 'a user made at sign-up is linked to the account that made it' do
    VueScaffold.config.sso_signup = true
    VueScaffold.config.sso_link_email = nil
    @claims = { sub: 'brand-new', email: 'fresh.person@example.org' }
    start
    assert_equal 'ok', callback
    made = VueScaffold::Identity.find_by!(subject: 'brand-new').user
    assert_equal [ [ ISSUER, 'brand-new' ] ], subjects(made)
    assert_equal 'fresh.person@example.org', made.email
    reset!
    @claims = { sub: 'brand-new', email: 'renamed@example.org' }
    start
    assert_equal 'ok', callback
    assert_equal 1, VueScaffold::Identity.where(subject: 'brand-new').count    # the same user, not a second one
  end

  OTHER = 'https://other-idp.example.test'

  def second_provider!(**options)
    other = { issuer: OTHER, authorization_endpoint: "#{OTHER}/authorize", token_endpoint: "#{OTHER}/token", jwks_uri: "#{OTHER}/jwks",
              id_token_signing_alg_values_supported: [ 'RS256' ], token_endpoint_auth_methods_supported: %w[client_secret_basic] }
    stub_request(:get, "#{OTHER}/.well-known/openid-configuration").to_return(status: 200, body: other.to_json)
    stub_request(:get, "#{OTHER}/jwks").to_return(status: 200, body: JWT::JWK::Set.new([ JWK ]).export.to_json)
    stub_request(:post, "#{OTHER}/token").to_return do
      { status: 200, body: { access_token: 'at', token_type: 'Bearer', id_token: id_token }.to_json, headers: { 'Content-Type' => 'application/json' } }
    end
    VueScaffold.config.sso = { 'corp' => VueScaffold::SSO::OpenIDConnect.new(issuer: ISSUER, client_id: CLIENT_ID, client_secret: 's3cret', label: :'security.texts.sso_connect'),
                               'other' => VueScaffold::SSO::OpenIDConnect.new(issuer: OTHER, client_id: CLIENT_ID, client_secret: 's3cret', label: 'Other provider', **options) }
  end

  test 'several providers: the login screens list each with its label, and each sign-in checks the provider it started with' do
    second_provider!
    get '/en/projects'
    providers = JSON.parse(css_select('meta[name=vs-session-sso]').first['content'])
    assert_equal [ [ 'corp', '/en/sessions/sso?provider=corp', 'Connect with single sign-on' ], [ 'other', '/en/sessions/sso?provider=other', 'Other provider' ] ],
                 providers.map { |p| p.values_at('key', 'url', 'label') }
    get '/en/login'
    assert_select 'a[href=?]', '/en/login/sso?provider=other', text: 'Other provider'
    start(provider: 'other')
    assert_equal "#{OTHER}/authorize", @authorize['_url_']
    @claims = { iss: ISSUER }                                                  # a token from the other issuer: refused
    assert_equal 'failed', callback
    @claims = { iss: OTHER }
    start(provider: 'other')
    assert_equal 'ok', callback                                                # (linked by its email: config.sso_link_email)
    assert_equal [ OTHER ], subjects(user).map(&:first)
    get '/en/sessions/sso', params: { provider: 'nowhere' }
    assert_response :not_found
  end

  test "a provider's icon shows on its button in both login screens; one without has none" do
    second_provider!(icon: '/images/sso/other.svg')
    get '/en/projects'
    providers = JSON.parse(css_select('meta[name=vs-session-sso]').first['content'])
    assert_equal [ nil, '/images/sso/other.svg' ], providers.map { |p| p['icon'] }
    get '/en/login'
    assert_select 'a[href=?] img[src=?]', '/en/login/sso?provider=other', '/images/sso/other.svg'
    assert_select 'a[href=?] img', '/en/login/sso?provider=corp', count: 0
  end

  test "a provider's own settings take over config's: sign-up for one, not the other" do
    VueScaffold.config.sso_signup = false
    VueScaffold.config.sso_link_email = nil
    second_provider!(signup: true)
    @claims = { iss: OTHER, sub: 'fresh-1', email: 'fresh@example.org' }
    start(provider: 'other')
    assert_equal 'ok', callback                                                # this provider signs up
    assert_equal OTHER, VueScaffold::Identity.find_by!(subject: 'fresh-1').issuer
    reset!
    @claims = { sub: 'fresh-2', email: 'fresh2@example.org' }
    start(provider: 'corp')
    assert_equal 'unknown', callback                                           # the other doesn't
  end

  class LegacyProvider
    Token = Struct.new(:params)
    attr_accessor :email

    def authorize_url(_request) = 'https://legacy.example/authorize?client_id=abc&scope=openid'
    def token(code, _request) = code == 'good' ? Token.new({ 'id_token' => JWT.encode({ iss: 'https://legacy.example', sub: 'legacy-1', email: email, email_verified: true, exp: 5.minutes.from_now.to_i }, nil, 'none') }) : nil
  end

  test 'a provider with the earlier interface still works, with the state checked here' do
    legacy = LegacyProvider.new
    legacy.email = user.email
    VueScaffold.config.sso = legacy
    start
    assert_equal 'https://legacy.example/authorize', @authorize['_url_']
    assert_equal 'abc', @authorize['client_id']
    assert @authorize['state'].present?
    assert_equal 'failed', callback(code: 'good', state: 'forged')
    start
    assert_equal 'failed', callback(code: 'bad')
    start
    assert_equal 'ok', callback(code: 'good')
    assert signed_in?
  end
end
