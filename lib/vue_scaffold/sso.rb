require 'net/http'

# Single sign-on (config.sso): the OpenID Connect authorization code flow.
#
# config.sso is one provider, or several by key, in the order the login
# screens list them:
#
#   config.sso = {
#     microsoft: VueScaffold::SSO::OpenIDConnect.new(issuer: ..., label: :'sso.microsoft', signup: true),
#     google: VueScaffold::SSO::OpenIDConnect.new(issuer: 'https://accounts.google.com', label: 'Google')
#   }
#
# Each attempt remembers its provider (the callback is checked against that
# one only). A provider may set its own signup, accept_unverified_email,
# link_email and email_claim; without them, config's sso_* apply.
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

  # One sign-in: what the callback must match, and the PKCE verifier; link:
  # the id of the signed-in user connecting this account (from the profile),
  # confirm: of the signed-in user confirming it's them with an account they
  # connected before; both nil for a sign-in (so an abandoned connect or
  # confirmation leaves nothing behind).
  # (at: when it started; a confirmation's sign-in at the provider must be
  # newer, auth_time)
  Attempt = Struct.new(:state, :nonce, :code_verifier, :redirect_uri, :prompt, :provider, :link, :confirm, :frontend, :at, keyword_init: true) do
    def code_challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(code_verifier), padding: false)
  end

  module_function

  DEFAULT_KEY = 'sso' # (config.sso a single provider)

  # { key => provider }, in the order given: config.sso, else sso_file's
  def providers
    sso = VueScaffold.config.sso || file_providers
    return {} if sso.nil?
    (sso.is_a?(Hash) ? sso : { DEFAULT_KEY => sso }).to_h { |key, provider| [ key.to_s, provider ] }
  end

  # ---- each server's own providers, from a file (config.sso_file) ----
  #
  #   vis:                                   # the provider's key (vs_sso, ?provider=)
  #     issuer: https://identity.example.org
  #     client_id: abc
  #     client_secret: <%= Rails.application.credentials.dig(:vis, :client_secret) %>
  #     scope: openid email                  # (default: openid email profile)
  #     redirect_uri: https://%{host}/admin/sessions/authorize   # (default: this
  #                                          #  request's host, the mount path's)
  #     label: sso_providers.vis             # a translation key, or the text itself
  #     icon: /images/sso/vis.png
  #     signup: false                        # and accept_unverified_email,
  #     link_email: email                    #  email_claim: this server's defaults
  #     keep_claims: [oid]                   # claims kept on the account (its data)
  #
  # Read once, at the first use after boot (a change: a restart, as for
  # database.yml). A key it doesn't know raises (a typo, not a quiet gap).

  FILE_KEYS = %w[issuer client_id client_secret scope redirect_uri token_auth params leeway label icon signup accept_unverified_email link_email email_claim keep_claims].freeze

  def file_providers
    path = VueScaffold.config.sso_file || (Rails.root.join('config', 'sso.yml') if defined?(Rails.root) && Rails.root)
    return nil unless path
    @file_providers = nil unless @file_providers_path == path.to_s
    @file_providers_path = path.to_s
    @file_providers ||= File.exist?(path) ? load_file(path) : {}
  end

  # The providers a file describes: { key => VueScaffold::SSO::OpenIDConnect }
  def load_file(path)
    data = YAML.safe_load(ERB.new(File.read(path)).result, aliases: true) || {}
    raise ArgumentError, "#{path}: a provider key and its settings, for each provider" unless data.is_a?(Hash)
    data.to_h do |key, settings|
      raise ArgumentError, "#{path}: #{key}: its settings (issuer, client_id, ...)" unless settings.is_a?(Hash)
      unknown = settings.keys.map(&:to_s) - FILE_KEYS
      raise ArgumentError, "#{path}: #{key}: #{unknown.join(', ')} unknown (#{FILE_KEYS.join(', ')})" if unknown.any?
      options = settings.transform_keys(&:to_sym)
      label = options[:label].to_s
      options[:label] = label.match?(/\A[a-z0-9_]+(\.[a-z0-9_]+)+\z/) ? label.to_sym : label.presence # (a translation key, or the text)
      options[:link_email] = options[:link_email].to_sym if options[:link_email].is_a?(String)
      if (uri = options[:redirect_uri]).is_a?(String) && uri.include?('%{host}')
        options[:redirect_uri] = ->(request) { uri.gsub('%{host}', request.host) }
      end
      [ key.to_s, OpenIDConnect.new(**options) ]
    end
  end

  def enabled? = providers.any?
  def key?(key) = providers.key?(key.to_s)

  # the key a request names (provider=...), or the first provider's
  def key_for(key) = key.to_s.presence || providers.keys.first

  # A provider's own setting (signup, accept_unverified_email, link_email,
  # email_claim), or config's sso_<name>
  def setting(key, name)
    override = Thread.current[:vs_sso_frontend]&.dig(name.to_sym)
    return override if !override.nil? && OVERRIDABLE.include?(name.to_sym) # (a frontend's own: VueScaffold::Authentication.vs_sso)
    provider = providers[key.to_s]
    own = provider.respond_to?(name) ? provider.public_send(name) : nil
    own.nil? ? VueScaffold.config.public_send("sso_#{name}") : own
  end

  # ---- frontends: an app's own pages with their own single sign-on
  # behaviour (VueScaffold::Authentication.vs_sso). Their sign-ins go
  # through the gem's routes, so the link names its frontend (its
  # controller_path); the attempt keeps it; its options are read from the
  # controller, never from the request. ----

  # what a frontend may set, only ever to false: tighter than the defaults
  OVERRIDABLE = %i[signup link_email accept_unverified_email].freeze

  # controller_path => controller class name, of the controllers declaring vs_sso
  def frontends = (@frontends ||= {})
  def register_frontend(path, class_name) = frontends[path.to_s] = class_name.to_s

  # A frontend's options ({ providers:, signup:, ... }), or nil: not a
  # controller declaring vs_sso. Its name is looked up (a controller not
  # loaded yet: one the routes know of), never turned into any constant.
  def frontend(name)
    name = name.to_s
    return nil unless name.match?(%r{\A[a-z0-9_]+(/[a-z0-9_]+)*\z})
    class_name = frontends[name] || ("#{name.camelize}Controller" if Rails.application.routes.routes.any? { |route| route.defaults[:controller] == name })
    klass = class_name&.safe_constantize
    klass.is_a?(Class) && klass < ActionController::Metal && klass.respond_to?(:vs_sso_options) ? klass.vs_sso_options : nil
  end

  # the provider keys a frontend shows (nil options: all of them), of those
  # this server has (one it names that this server's file hasn't: not shown)
  def frontend_provider_keys(options)
    keys = options && options[:providers]
    keys ? keys & providers.keys : providers.keys
  end

  # the block run with a frontend's options in force (nil: the defaults)
  def with_frontend(options)
    before = Thread.current[:vs_sso_frontend]
    Thread.current[:vs_sso_frontend] = options
    yield
  ensure
    Thread.current[:vs_sso_frontend] = before
  end

  # What an audit says of a provider ({ provider: its name, provider_key: its
  # key }): its label as it is when written, in the site's default language
  # (fixed: the audit never changes when the label does); the one provider,
  # unnamed: "SSO"
  def audit_meta(key)
    key = key_for(key)
    name = I18n.with_locale(I18n.default_locale) { name(key) } || (key == DEFAULT_KEY ? 'SSO' : key)
    { 'provider' => name, 'provider_key' => key }
  end

  # The text of a provider's sign-in link: its label, else "Connect with
  # single sign-on"
  def label(key) = name(key) || I18n.t('security.texts.sso_connect')

  # A provider's icon (an image URL), or nil
  def icon(key)
    provider = providers[key.to_s]
    (provider.respond_to?(:icon) ? provider.icon : nil).presence&.to_s
  end

  # A provider's own label (a Symbol: translated), or nil
  def name(key)
    provider = providers[key.to_s]
    own = provider.respond_to?(:label) ? provider.label : nil
    case own
    when Symbol then I18n.t(own, default: own.to_s.split('.').last.humanize)
    when String then own.presence
    end
  end

  # The sign-in methods (OpenID Connect "amr", RFC 8176) that are a second
  # factor at the provider: multi-factor, hardware or software key,
  # biometrics, smart card; and Entra ID's Windows Hello and RSA token. Not
  # "otp": some providers say it for a sign-in by an emailed or texted code
  # alone (a provider's real second step says "mfa" too).
  SECOND_FACTORS = %w[mfa hwk swk fpt face iris retina vbm sc ngcmfa rsa fido].freeze

  # Whether the provider says the user signed in there with a second factor:
  # then a user's local one-time password isn't asked again.
  def second_factor?(claims)
    (Array(claims['amr']).map(&:to_s) & SECOND_FACTORS).any?
  end

  def provider(key = nil)
    sso = providers[key_for(key)]
    sso && !sso.respond_to?(:claims) && sso.respond_to?(:token) ? LegacyProvider.new(sso) : sso
  end

  # Where the provider sends the browser back: the provider's redirect_uri
  # when it has one, else <mount path>/sessions/authorize on this host (the
  # same for every provider: the attempt knows which one it is)
  def redirect_uri(request, key = nil)
    sso = providers[key_for(key)]
    sso.respond_to?(:redirect_uri) ? sso.redirect_uri(request) : default_redirect_uri(request)
  end

  # sessions/authorize under the mount path: https://<host>/admin/sessions/authorize
  def default_redirect_uri(request) = "#{request.base_url}#{VueScaffold.config.mount_path}/sessions/authorize"

  def begin!(session, request, prompt: nil, provider: nil, link: nil, confirm: nil, frontend: nil)
    key = key_for(provider)
    attempt = Attempt.new(state: SecureRandom.urlsafe_base64(32), nonce: SecureRandom.urlsafe_base64(32),
                          code_verifier: SecureRandom.urlsafe_base64(48), redirect_uri: redirect_uri(request, key),
                          prompt: (confirm ? 'login' : prompt.presence_in(PROMPTS)), provider: key, link: link&.to_s, confirm: confirm&.to_s,
                          frontend: frontend&.to_s, at: Time.now.to_i) # (confirming: always a fresh sign-in at the provider)
    session[SESSION_KEY] = attempt.to_h.transform_keys(&:to_s)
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

  # Whether the provider's sign-in (auth_time) came after the attempt
  # started, a minute's leeway: a confirmation must be a fresh sign-in, not
  # a provider session left open. Without auth_time (a provider that sends
  # none): the prompt=login asked is relied on.
  def fresh_sign_in?(claims, attempt)
    return true if claims['auth_time'].blank?
    claims['auth_time'].to_i >= attempt.at.to_i - 60
  end

  # The user these claims sign in, or nil (no account). (config.sso_user
  # taking three arguments gets the provider's key too.)
  def user_for(claims, request, key = nil)
    hook = VueScaffold.config.sso_user
    return default_user(claims, key_for(key)) unless hook
    hook.arity == 3 || hook.arity < -3 ? hook.call(claims, request, key_for(key)) : hook.call(claims, request)
  end

  # The email that identifies the user: the first config.sso_email_claim
  # present in the claims. email_verified describes the "email" claim, so an
  # "email" the provider doesn't say is verified is not used, unless
  # config.sso_accept_unverified_email (one marked unverified: never).
  def email_from(claims, key = nil)
    Array(setting(key_for(key), :email_claim).presence || 'email').each do |claim|
      value = claims[claim.to_s].to_s.strip.downcase
      next if value.empty?
      if claim.to_s == 'email'
        verified = claims['email_verified']
        next if [ false, 'false' ].include?(verified)
        next unless [ true, 'true' ].include?(verified) || setting(key_for(key), :accept_unverified_email)
      end
      return value
    end
    nil
  end

  # The provider's account: its issuer and subject ("sub"), the pair an
  # identity (VueScaffold::Identity) links to a user; nil without both, or
  # when the issuer isn't the provider's own: a provider declaring its issuer
  # answers for that issuer only, and one that doesn't (a custom or legacy
  # provider) never for another provider's (so the weakest provider can't
  # sign in as the users of another).
  def account(claims, key = nil)
    issuer = claims['iss'].to_s
    subject = claims['sub'].to_s
    return nil if issuer.empty? || subject.empty?
    key = key_for(key)
    own = declared_issuer(key)
    if own
      return nil unless issuer.chomp('/') == own
    else
      return nil if providers.keys.any? { |other| other != key && declared_issuer(other) == issuer.chomp('/') }
    end
    [ issuer, subject ]
  end

  # The issuer a provider declares (OpenIDConnect's), without a trailing
  # slash; nil: it declares none
  def declared_issuer(key)
    provider = providers[key.to_s]
    provider.respond_to?(:issuer) ? provider.issuer.to_s.chomp('/').presence : nil
  end

  # The identity linked to the provider's account, or nil. A provider
  # declaring no issuer only finds the identities it linked itself.
  def identity_for(claims, key = nil)
    key = key_for(key)
    issuer, subject = account(claims, key)
    return nil unless subject
    identity = VueScaffold::Identity.find_by(issuer: issuer, subject: subject)
    identity if identity && (declared_issuer(key) || identity.provider.to_s == key)
  end

  # The user an identity links to the provider's account (issuer, subject),
  # never one found by email: a user connects their accounts themselves,
  # signed in, from their profile (Authenticator#sso_link). With sso_signup,
  # an account linked to nobody gets a new user, linked to it, with no
  # permissions until a group admin adds them to groups (its email, from
  # the email claim, the user's primary contact address).
  def default_user(claims, key = nil)
    key = key_for(key)
    issuer, subject = account(claims, key)
    return nil unless subject
    return nil if VueScaffold::Identity.exists?(issuer: issuer, subject: subject) && !(identity = identity_for(claims, key)) # (another provider's)
    return identity.user if identity
    email = email_from(claims, key)
    linked = email && link_by_email(email, issuer, subject, key)
    return linked unless linked.nil?
    return nil unless setting(key, :signup) && email
    VueScaffold::Audit.set(operator: nil, message: 'new_user_sso', message_meta: audit_meta(key)) # ("New user via single sign-on (<its name>)")
    login = email.split('@').first
    10.times do |retry_count|
      candidate = retry_count.zero? ? login : "#{login}_#{retry_count}"
      VueScaffold::Audit.set(operator: candidate) # (the user and their account made by the person signing up: not Anonymous)
      user = VueScaffold.trusted_write do
        VueScaffold::User.transaction(requires_new: true) do
          made = VueScaffold::User.create(email: email, name: claims['name'].presence || claims['full_name'].presence || login, login: candidate)
          raise ActiveRecord::Rollback unless made.persisted?
          made.identities.create!(issuer: issuer, subject: subject, provider: key, email: email)
          made
        end
      end
      return user if user&.persisted?
    end
    nil
  end

  # The provider's keep_claims (e.g. Entra ID's oid: its directory's id for
  # the person) kept on the account they sign in or connect with, in its
  # data's "claims": an app finds the account by them (refreshed each time)
  # Then config.sso_identity_used, with the account (each sign-in and link,
  # its claims kept or not).
  def keep_claims!(claims, key = nil)
    identity = identity_for(claims, key) or return
    provider = providers[key_for(key).to_s]
    names = provider.respond_to?(:keep_claims) ? Array(provider.keep_claims) : []
    kept = claims.to_h.transform_keys(&:to_s).slice(*names).transform_values(&:to_s)
    if names.any? && identity.data.to_h['claims'] != kept
      VueScaffold.trusted_write { VueScaffold::Audit.disable { identity.update_columns(data: identity.data.to_h.merge('claims' => kept)) } }
    end
    identity_used!(identity)
  end

  # config.sso_identity_used, called with an account just signed in with or
  # linked; its failure logged, never the sign-in's
  def identity_used!(identity)
    hook = VueScaffold.config.sso_identity_used or return
    hook.call(identity)
  rescue StandardError => e
    (VueScaffold.config.logger || Rails.logger)&.error("sso_identity_used: #{e.class}: #{e.message}")
    nil
  end

  # Records an identity for the user (the account linked): config key and
  # email kept for display; audited, and the user emailed
  def link!(user, issuer, subject, key, email)
    identity = VueScaffold.trusted_write { user.identities.create!(issuer: issuer, subject: subject, provider: key, email: email) }
    VueScaffold::SecurityMailer.sign_in_method_notice(user, identity.to_label, added: true).deliver_later
    identity
  end

  # config.sso_link_email: the one enabled, unlinked user (never a kiosk
  # one: password only) whose column holds
  # the email, linked to the account (false: several match, refused; nil:
  # none, or not configured)
  def link_by_email(email, issuer, subject, key = nil)
    column = setting(key_for(key), :link_email).presence&.to_s
    return nil unless column
    unless VueScaffold::User.columns_hash.key?(column)
      VueScaffold.config.logger&.error("vue_scaffold: config.sso_link_email names #{column}, which #{VueScaffold::User.table_name} hasn't: nobody linked by email")
      return nil
    end
    unlinked = VueScaffold::User.where.not(id: VueScaffold::Identity.where(issuer: issuer).select(:user_id)) # (none of this provider yet)
    candidates = unlinked.where(enabled: true, immutable: false).where("lower(#{VueScaffold::User.connection.quote_column_name(column)}) = ?", email).limit(2).to_a
    return nil if candidates.empty?
    return false if candidates.size > 1 # (which of them: an admin's call; they connect it themselves)
    user = candidates.first
    VueScaffold::Audit.set(operator: nil, user_id: user.id, user_login: user.login) # (its account made by them: not Anonymous)
    link!(user, issuer, subject, key_for(key), email)
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'sso_linked', meta: audit_meta(key))
    user
  end

  # ---- an empty user's account taken over (config.sso_adopt_empty_users) ----

  # Whether the user holds nothing: no password, no other account, not an
  # admin nor a kiosk user, no API token nor one-time password, no group
  # membership, no row of any table pointing at them (the database's
  # foreign keys to the users table, and every model's belongs_to a user;
  # bookkeeping left out: their accounts, remembered devices, the audit
  # trail, config.sso_user_empty_ignore), and config.sso_user_empty agreeing.
  # Anything failing: not empty (a refusal, never a deletion).
  def empty_user?(user, identity)
    return false if user.password_digest.present? || user.admin? || user.immutable
    return false if user.tokens.to_h.slice('api', 'otp').values.any?(&:present?)
    return false if VueScaffold::Identity.where(user_id: user.id).where.not(id: identity.id).exists?
    return false if VueScaffold::Membership.where(user_id: user.id).exists?
    # (in a savepoint: a query refused there never spoils the transaction it runs in)
    return false if VueScaffold::User.transaction(requires_new: true) { referenced?(user) }
    hook = VueScaffold.config.sso_user_empty
    hook.nil? || hook.call(user) == true
  rescue StandardError => e
    VueScaffold.config.logger&.error("vue_scaffold: whether user #{user.id} is empty: #{e.class}: #{e.message} (taken as not)")
    false
  end

  # any row pointing at the user (but bookkeeping's)
  def referenced?(user)
    connection = VueScaffold::User.connection
    regclass = ->(table) { connection.select_value("SELECT #{connection.quote(table)}::regclass::text") }
    users = regclass.(VueScaffold::User.table_name)
    references = connection.select_rows(<<~SQL)
      SELECT c.conrelid::regclass::text, a.attname
        FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = ANY (c.conkey)
       WHERE c.contype = 'f' AND c.confrelid = #{connection.quote(users)}::regclass
    SQL
    Rails.application.eager_load! unless Rails.application.config.eager_load # (every model's belongs_to: rare, so loading them is fine)
    ActiveRecord::Base.descendants.each do |model|
      next if model.abstract_class? || model.name.nil? || !(model.table_exists? rescue false)
      model.reflect_on_all_associations(:belongs_to).each do |association|
        next if association.polymorphic?
        klass = association.klass rescue nil
        references << [ regclass.(model.table_name), association.foreign_key.to_s ] if klass && klass <= VueScaffold::User
      end
    end
    ignored = ([ VueScaffold::Identity, VueScaffold::TrustedDevice, VueScaffold::Audit ].map(&:table_name) + Array(VueScaffold.config.sso_user_empty_ignore)).map { |table| regclass.(table) }
    references.uniq.reject { |table, _| ignored.include?(table) }.any? do |table, column|
      itself = table == users ? " AND #{connection.quote_column_name(VueScaffold::User.primary_key)} <> #{connection.quote(user.id)}" : ''
      connection.select_value("SELECT 1 FROM #{connection.quote_table_name(table)} WHERE #{connection.quote_column_name(column)} = #{connection.quote(user.id)}#{itself} LIMIT 1").present?
    end
  end

  # The account (identity) of an empty user moved to the user connecting it
  # (they proved both: signed in here lately, and at the provider just now),
  # the empty user deleted and signed out: true; false when it isn't to be
  # (turned off, not empty, the user has another account of that provider)
  def adopt!(identity, user, key, email)
    return false unless VueScaffold.config.sso_adopt_empty_users
    empty = identity.user
    return false if empty.nil? || empty.id == user.id
    return false if VueScaffold::Identity.where(user_id: user.id, issuer: identity.issuer).exists?
    return false unless empty_user?(empty, identity)
    VueScaffold.trusted_write do
      VueScaffold::User.transaction(requires_new: true) do
        identity.update!(user_id: user.id, provider: key_for(key), email: email.presence || identity.email, last_used_at: nil, last_used_ip: nil)
        VueScaffold::Audit.set(message: 'sso_adopted', message_meta: audit_meta(key))
        VueScaffold::User.unscoped.find(empty.id).destroy! # (nothing of its own to go with it)
      end
    end
    sessions = ActiveRecord::SessionStore::Session.where("data->>'user_id' = ?", empty.id.to_s)
    VueScaffold::Cable.disconnect_sessions(sessions.pluck(:session_id))
    sessions.delete_all
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'sso_adopted', meta: audit_meta(key))
    VueScaffold::SecurityMailer.sign_in_method_notice(user, identity.to_label, added: true).deliver_later
    true
  rescue StandardError => e
    VueScaffold.config.logger&.error("vue_scaffold: an empty user's account not taken over: #{e.class}: #{e.message}")
    false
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
    # label: the login screens' link text (a Symbol: translated). signup,
    # accept_unverified_email, link_email, email_claim: this provider's own
    # (nil: config.sso_<name>). icon: an image URL shown beside the label
    # (e.g. '/images/sso/google.svg').
    attr_reader :label, :icon, :signup, :accept_unverified_email, :link_email, :email_claim, :keep_claims

    def initialize(issuer:, client_id:, client_secret: nil, scope: 'openid email profile', redirect_uri: nil,
                   token_auth: nil, params: {}, leeway: 60, label: nil, icon: nil, signup: nil, accept_unverified_email: nil, link_email: nil, email_claim: nil, keep_claims: nil)
      @label = label
      @icon = icon
      @signup = signup
      @accept_unverified_email = accept_unverified_email
      @link_email = link_email
      @email_claim = email_claim
      @keep_claims = Array(keep_claims).map(&:to_s) # (kept on the account at each sign-in: VueScaffold::SSO.keep_claims!)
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
      query[:max_age] = 0 if attempt.confirm.present? # (and auth_time in the token, checked against the attempt)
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
