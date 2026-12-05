require 'net/http'

# Single sign-on (config.sso): the OpenID Connect authorization code flow.
#
# The login dialog opens GET /sessions/sso in a popup. That starts an attempt
# (state, nonce and a PKCE code verifier kept in the session) and redirects to
# the provider; the provider sends the browser back to <mount>/sessions/authorize,
# where the attempt is taken from the session (once, within EXPIRY) and the
# state must match, so a callback link from someone else cannot sign you in.
# The provider turns the code into verified claims, a user is found for them
# (config.sso_user, or by email), and the popup reports to the page.
#
# A provider is any object with
#
#   authorize_url(request, attempt) -> the provider's authorization URL
#   claims(code, request, attempt)  -> the verified ID token claims (Hash)
#
# VueScaffold::SSO::OpenIDConnect is one for any OpenID Connect provider.
# Providers written for older versions (authorize_url(request) and
# token(code, request)) still work: see LegacyProvider.
module VueScaffold::SSO
  class Error < StandardError; end

  SESSION_KEY = 'vs_sso'
  EXPIRY = 10.minutes
  PROMPTS = %w[login select_account consent].freeze

  # One sign-in: what the callback must match, and the PKCE verifier.
  Attempt = Struct.new(:state, :nonce, :code_verifier, :redirect_uri, :prompt, keyword_init: true) do
    def code_challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(code_verifier), padding: false)
  end

  module_function

  def enabled? = !VueScaffold.config.sso.nil?

  # The sign-in methods (OpenID Connect "amr", RFC 8176) that are a second
  # factor at the provider: multi-factor, one-time code, hardware or software
  # key, biometrics, smart card; and Entra ID's Windows Hello and RSA token.
  SECOND_FACTORS = %w[mfa otp hwk swk fpt face iris retina vbm sc ngcmfa rsa fido].freeze

  # Whether the provider says the user signed in there with a second factor:
  # then a user's local one-time password isn't asked again.
  def second_factor?(claims)
    (Array(claims['amr']).map(&:to_s) & SECOND_FACTORS).any?
  end

  def provider
    sso = VueScaffold.config.sso
    sso && !sso.respond_to?(:claims) && sso.respond_to?(:token) ? LegacyProvider.new(sso) : sso
  end

  # Where the provider sends the browser back: the provider's redirect_uri
  # when it has one, else <mount path>/sessions/authorize on this host.
  def redirect_uri(request)
    sso = VueScaffold.config.sso
    sso.respond_to?(:redirect_uri) ? sso.redirect_uri(request) : default_redirect_uri(request)
  end

  # sessions/authorize under the mount path: https://<host>/admin/sessions/authorize
  def default_redirect_uri(request) = "#{request.base_url}#{VueScaffold.config.mount_path}/sessions/authorize"

  def begin!(session, request, prompt: nil)
    attempt = Attempt.new(state: SecureRandom.urlsafe_base64(32), nonce: SecureRandom.urlsafe_base64(32),
                          code_verifier: SecureRandom.urlsafe_base64(48), redirect_uri: redirect_uri(request),
                          prompt: prompt.presence_in(PROMPTS))
    session[SESSION_KEY] = attempt.to_h.transform_keys(&:to_s).merge('at' => Time.now.to_i)
    attempt
  end

  # The attempt this callback answers (removed from the session either way),
  # or nil: none started, expired, or another state.
  def finish!(session, state)
    data = session.delete(SESSION_KEY)
    return nil unless data.is_a?(Hash) && state.is_a?(String) && state.present?
    data = data.transform_keys(&:to_s)
    return nil if Time.now.to_i - data['at'].to_i > EXPIRY.to_i
    return nil unless ActiveSupport::SecurityUtils.secure_compare(data['state'].to_s, state)
    Attempt.new(**data.slice(*Attempt.members.map(&:to_s)).transform_keys(&:to_sym))
  end

  # The user these claims sign in, or nil (no account).
  def user_for(claims, request)
    hook = VueScaffold.config.sso_user
    hook ? hook.call(claims, request) : default_user(claims)
  end

  # The email that identifies the user: the first config.sso_email_claim
  # present in the claims. email_verified describes the "email" claim, so an
  # "email" the provider doesn't say is verified is not used, unless
  # config.sso_accept_unverified_email (one marked unverified: never).
  def email_from(claims)
    Array(VueScaffold.config.sso_email_claim.presence || 'email').each do |claim|
      value = claims[claim.to_s].to_s.strip.downcase
      next if value.empty?
      if claim.to_s == 'email'
        verified = claims['email_verified']
        next if [ false, 'false' ].include?(verified)
        next unless [ true, 'true' ].include?(verified) || VueScaffold.config.sso_accept_unverified_email
      end
      return value
    end
    nil
  end

  # The provider's account: its issuer and subject ("sub"), the pair a user
  # is linked by; nil without both.
  def account(claims)
    issuer = claims['iss'].to_s
    subject = claims['sub'].to_s
    [ issuer, subject ] unless issuer.empty? || subject.empty?
  end

  # The user linked to the provider's account (sso_issuer, sso_subject),
  # never one found by email: a user links their account themselves, signed
  # in, from their profile (Authenticator#sso_link). With config.sso_signup,
  # an account linked to nobody gets a new user, linked to it, with no
  # permissions until a group admin adds them to groups (its email, from
  # config.sso_email_claim, only a contact address).
  def default_user(claims)
    issuer, subject = account(claims)
    return nil unless subject
    user = VueScaffold::User.find_by(sso_issuer: issuer, sso_subject: subject)
    return user if user
    email = email_from(claims)
    linked = email && link_by_email(email, issuer, subject)
    return linked unless linked.nil?
    return nil unless VueScaffold.config.sso_signup && email
    VueScaffold::Audit.set(operator: nil, message: 'new_user_sso')
    login = email.split('@').first
    10.times do |retry_count|
      candidate = retry_count.zero? ? login : "#{login}_#{retry_count}"
      user = VueScaffold.trusted_write { VueScaffold::User.create(email: email, name: claims['name'].presence || claims['full_name'].presence || login, login: candidate, sso_issuer: issuer, sso_subject: subject) }
      return user if user.persisted?
    end
    nil
  end

  # config.sso_link_email: the one enabled, unlinked user whose column holds
  # the email, linked to the account (false: several match, refused; nil:
  # none, or not configured)
  def link_by_email(email, issuer, subject)
    column = VueScaffold.config.sso_link_email.presence&.to_s
    return nil unless column
    unless VueScaffold::User.columns_hash.key?(column)
      VueScaffold.config.logger&.error("vue_scaffold: config.sso_link_email names #{column}, which #{VueScaffold::User.table_name} hasn't: nobody linked by email")
      return nil
    end
    candidates = VueScaffold::User.where(enabled: true, sso_subject: nil).where("lower(#{VueScaffold::User.connection.quote_column_name(column)}) = ?", email).limit(2).to_a
    return nil if candidates.empty?
    return false if candidates.size > 1 # (which of them: an admin's call; they connect it themselves)
    user = candidates.first
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.update_columns(sso_issuer: issuer, sso_subject: subject) } }
    VueScaffold::Audit.set(operator: nil, user_id: user.id, user_login: user.login)
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'sso_linked')
    user
  end

  # Net::HTTP request: [status, body].
  def http(method, url, headers: {}, body: nil)
    uri = URI(url)
    request = (method == :post ? Net::HTTP::Post : Net::HTTP::Get).new(uri, { 'Accept' => 'application/json' }.merge(headers))
    request.body = body if body
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 5, read_timeout: 10) { |h| h.request(request) }
    [ response.code.to_i, response.body.to_s ]
  end

  # Any OpenID Connect provider (Microsoft Entra ID, Google, Okta, Auth0,
  # Keycloak, Authentik, ...), from its issuer URL:
  #
  #   config.sso = VueScaffold::SSO::OpenIDConnect.new(
  #     issuer: 'https://login.microsoftonline.com/<tenant id>/v2.0',
  #     client_id: ..., client_secret: ...)
  #
  # Endpoints and signing keys come from the issuer's discovery document
  # (/.well-known/openid-configuration). The code is exchanged with PKCE
  # (S256); the ID token's signature is verified against the issuer's keys
  # (JWKS, refetched when a new key appears), and its issuer, audience,
  # expiry and nonce are checked.
  class OpenIDConnect
    ALGORITHMS = %w[RS256 RS384 RS512 PS256 PS384 PS512 ES256 ES384 ES512].freeze # never "none" or HS*
    CACHE_TTL = 1.hour

    attr_reader :issuer, :client_id, :scope

    # scope: the claims asked for ("email" for matching users by email).
    # redirect_uri: string, or ->(request) { ... }; default <mount path>/sessions/authorize.
    # token_auth: :basic or :post (client secret in the Authorization header
    # or the form); default from the discovery document. params: extra
    # authorization parameters (e.g. { hd: 'example.org' } for Google).
    def initialize(issuer:, client_id:, client_secret: nil, scope: 'openid email profile', redirect_uri: nil,
                   token_auth: nil, params: {}, leeway: 60)
      @issuer = issuer.to_s.chomp('/')
      @client_id = client_id
      @client_secret = client_secret
      @scope = scope
      @redirect_uri = redirect_uri
      @token_auth = token_auth&.to_sym
      @params = params
      @leeway = leeway
    end

    def redirect_uri(request)
      case @redirect_uri
      when nil then VueScaffold::SSO.default_redirect_uri(request)
      when Proc then @redirect_uri.call(request)
      else @redirect_uri.to_s
      end
    end

    def authorize_url(_request, attempt)
      query = { response_type: 'code', client_id: client_id, redirect_uri: attempt.redirect_uri, scope: scope,
                state: attempt.state, nonce: attempt.nonce, code_challenge: attempt.code_challenge,
                code_challenge_method: 'S256' }.merge(@params)
      query[:prompt] = attempt.prompt if attempt.prompt
      endpoint = discovery.fetch('authorization_endpoint')
      "#{endpoint}#{endpoint.include?('?') ? '&' : '?'}#{query.to_query}"
    end

    def claims(code, _request, attempt)
      form = { grant_type: 'authorization_code', code: code, redirect_uri: attempt.redirect_uri, code_verifier: attempt.code_verifier }
      headers = { 'Content-Type' => 'application/x-www-form-urlencoded' }
      if token_auth == :basic
        headers['Authorization'] = "Basic #{Base64.strict_encode64("#{CGI.escape(client_id.to_s)}:#{CGI.escape(@client_secret.to_s)}")}"
      else
        form[:client_id] = client_id
        form[:client_secret] = @client_secret if @client_secret
      end
      status, body = VueScaffold::SSO.http(:post, discovery.fetch('token_endpoint'), headers: headers, body: form.to_query)
      raise Error, "token endpoint answered #{status}" unless status == 200
      id_token = JSON.parse(body)['id_token']
      raise Error, 'no id_token in the token response' unless id_token.is_a?(String)
      verify(id_token, attempt.nonce)
    end

    # The ID token's claims, once its signature and contents check out.
    def verify(id_token, nonce)
      algorithms = Array(discovery['id_token_signing_alg_values_supported']) & ALGORITHMS
      payload, = JWT.decode(id_token, nil, true, algorithms: algorithms.presence || [ 'RS256' ], jwks: method(:jwks),
                            iss: discovery.fetch('issuer'), verify_iss: true, aud: client_id, verify_aud: true,
                            verify_expiration: true, verify_iat: true, leeway: @leeway, required_claims: %w[sub exp iat])
      raise Error, 'nonce does not match' unless nonce && ActiveSupport::SecurityUtils.secure_compare(payload['nonce'].to_s, nonce)
      raise Error, 'token was issued to another client' if Array(payload['aud']).size > 1 && payload['azp'] != client_id
      payload
    rescue JWT::DecodeError => e
      raise Error, e.message
    end

    def discovery
      return @discovery if @discovery && @discovery_at > CACHE_TTL.ago
      status, body = VueScaffold::SSO.http(:get, "#{issuer}/.well-known/openid-configuration")
      raise Error, "discovery answered #{status}" unless status == 200
      document = JSON.parse(body)
      raise Error, "discovery is for issuer #{document['issuer']}" unless document['issuer'].to_s.chomp('/') == issuer
      @discovery_at = Time.now
      @discovery = document
    end

    private

    def token_auth
      return @token_auth if @token_auth
      methods = Array(discovery['token_endpoint_auth_methods_supported'])
      methods.empty? || methods.include?('client_secret_basic') ? :basic : :post
    end

    # JWKS for JWT.decode: cached, fetched again (at most once a minute) when
    # a token is signed with a key not seen yet (the provider rotated keys).
    def jwks(options = {})
      if @jwks.nil? || @jwks_at < CACHE_TTL.ago || (options[:kid_not_found] && @jwks_at < 1.minute.ago)
        status, body = VueScaffold::SSO.http(:get, discovery.fetch('jwks_uri'))
        raise Error, "jwks answered #{status}" unless status == 200
        @jwks = JWT::JWK::Set.new(JSON.parse(body))
        @jwks_at = Time.now
      end
      @jwks
    end
  end

  # A provider with authorize_url(request) and token(code, request) (the
  # interface before OpenIDConnect): state and prompt are added to its URL,
  # and the id_token from its token response is read without a signature
  # check (it came straight from the provider's token endpoint over TLS,
  # OpenID Connect Core 3.1.3.7) but must not be expired.
  class LegacyProvider
    def initialize(provider) = @provider = provider

    def authorize_url(request, attempt)
      url = @provider.authorize_url(request).to_s
      query = { state: attempt.state }
      query[:prompt] = attempt.prompt if attempt.prompt
      "#{url}#{url.include?('?') ? '&' : '?'}#{query.to_query}"
    end

    def claims(code, request, _attempt)
      token = @provider.token(code, request)
      id_token = token.respond_to?(:params) ? token.params['id_token'] : token.to_s
      raise Error, 'no id_token' unless id_token.is_a?(String) && id_token.present?
      payload, = JWT.decode(id_token, nil, false)
      raise Error, 'id_token expired' if payload['exp'] && payload['exp'].to_i < Time.now.to_i - 60
      payload
    rescue JWT::DecodeError => e
      raise Error, e.message
    end
  end
end
