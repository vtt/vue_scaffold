# Every step of signing in and out (password, one-time password, password
# reset, single sign-on, sign-out), for the login dialog (SessionsController,
# JSON) and the sign-in pages (LoginsController, HTML): one set of rules for
# both. (VueScaffold::Authentication requires a signed-in user in controllers;
# VueScaffold::Session is a session's record.)
#
#   outcome = VueScaffold::Authenticator.new(controller).password(login, password, otp: code)
#   outcome.status  # :ok (signed in), :password_change (a forced change: not
#                   # signed in yet, data has the reset token), :unknown,
#                   # :invalid, :locked, :disabled, :otp_required, :otp_invalid
#
# A failed password or code counts towards the lockout; a sign-in gives the
# browser a new session (no session fixation) and drops the sockets of the
# old one, which reconnect with the new.
class VueScaffold::Authenticator
  Outcome = Struct.new(:status, :user, :data, keyword_init: true) do
    def ok? = status == :ok
    def data = self[:data] || {}
  end

  # The dialog's answers (it reads the status)
  STATUS_CODES = { ok: 200, password_change: 200, sent: 200, needs_password: 200, unknown: 403, invalid: 403,
                   disabled: 406, no_user: 406, invalid_token: 406, expired: 408, same_password: 409,
                   otp_required: 412, weak_password: 422, locked: 423, otp_invalid: 424, otp_setup: 428, turned_off: 403, throttled: 429 }.freeze

  # A path of this site to go back to after signing in, or nil: never another
  # site (//evil.example, \\evil.example, https://...), never a control character
  def self.local_path(path)
    path = path.to_s
    return nil unless path.start_with?('/') && !path.start_with?('//') && !path.include?('\\') && !path.match?(/[[:cntrl:]]/)
    uri = URI.parse(path)
    uri.host.nil? && uri.scheme.nil? ? path : nil
  rescue URI::InvalidURIError
    nil
  end

  def initialize(controller)
    @controller = controller
    @request = controller.request
  end

  # A login and password (and a one-time password code when the user has one)
  def password(login, password, otp: nil)
    user = VueScaffold::User.find_by(login: login.to_s.downcase)
    # an unknown login, or a user without a password (single sign-on only):
    # answered alike, a password check as long as a real one, locked as a
    # real login would be (no telling them apart by time or by the lockout)
    unless user&.password_digest
      BCrypt::Password.new(self.class.dummy_digest).is_password?(password.to_s)
      return Outcome.new(status: unknown_login_failed(login))
    end
    return Outcome.new(status: :locked, user: user) if locked?(user)
    return Outcome.new(status: :locked, user: user) if user.immutable && immutable_throttled?
    VueScaffold::Audit.set(ip_address: ip, user_id: user.id, user_login: user.login)
    unless user.try(:authenticate, password.to_s)
      failed_password(user)
      return Outcome.new(status: :invalid, user: user)
    end
    return Outcome.new(status: :disabled, user: user) unless user.enabled
    if user.tokens['otp'].to_s.length > 0
      return Outcome.new(status: :otp_required, user: user) if otp.nil?
      return Outcome.new(status: :otp_invalid, user: user) unless otp_sign_in(user, otp)
    elsif VueScaffold::Security.mfa_required?(user)
      # one is required (session_mfa_required) and the user has none: set up
      # here, the secret offered, then a code from it proves the app has it
      return Outcome.new(status: :otp_setup, user: user, data: { otp_secret: session_otp_secret(user) }) if otp.blank?
      return Outcome.new(status: :otp_invalid, user: user) unless otp_enable(user, otp, session_otp_secret(user))
    end
    signed_in(user)
  end

  # The secret to set a one-time password up with at sign-in, for a user who
  # must have one (session_mfa_required) and has none; else nil. It is this
  # session's own (session_otp_secret): someone else holding the password
  # sees another, and can't have the user enroll theirs.
  def otp_setup_secret(user)
    session_otp_secret(user) if user.tokens['otp'].to_s.empty? && VueScaffold::Security.mfa_required?(user)
  end

  # What a new password must be, for the forms that ask one
  def password_data = { password_minimum_length: VueScaffold::Security.password_minimum_length, password_rules: VueScaffold::Security.password_rules }

  # A digest of nothing, checked for unknown logins (made once, at bcrypt's cost)
  def self.dummy_digest = (@dummy_digest ||= BCrypt::Password.create(SecureRandom.hex(16)).to_s)

  # The sign-in pages' second step: the code of a user whose password checked
  # out moments before (kept in the session, never the password)
  # (after a single sign-on: sso true)
  def one_time_password(user, otp, sso: false)
    return Outcome.new(status: :locked, user: user) if locked?(user)
    return Outcome.new(status: :disabled, user: user) unless user.enabled
    VueScaffold::Audit.set(ip_address: ip, user_id: user.id, user_login: user.login)
    if user.tokens['otp'].to_s.length > 0
      return Outcome.new(status: :otp_invalid, user: user) unless otp_sign_in(user, otp.to_s)
    else # (one required, set up at this step)
      return Outcome.new(status: :otp_setup, user: user, data: { otp_secret: otp_setup_secret(user) }) if otp.blank? && otp_setup_secret(user)
      return Outcome.new(status: :otp_invalid, user: user) unless otp_setup_secret(user) && otp_enable(user, otp.to_s, session_otp_secret(user))
    end
    pending = session.delete(:vs_pending_login)
    return signed_in(user) unless sso
    @sso_identity = VueScaffold::Identity.find_by(id: pending['identity']) if pending.is_a?(Hash) && pending['identity'] # (the account it signed in with)
    sso_signed_in(user, pending.is_a?(Hash) ? pending['provider'] : nil)
    Outcome.new(status: :ok, user: user)
  end

  # The user a password reset is for (an immutable user resets nothing:
  # answered as no such user)
  def reset_user(login, email)
    VueScaffold::User.find_by(enabled: true, immutable: false, login: login.to_s.downcase, email: email.to_s.downcase)
  end

  # A login and email typed for a reset: the user, or nil (counted against
  # the browser's IP address; see reset_throttled?)
  def reset_lookup(login, email)
    user = reset_user(login, email)
    reset_failed! unless user
    user
  end

  # Whether this IP address typed lockout_attempts logins and emails that do
  # not belong together within lockout_expiry: its resets are refused until
  # then (someone who knows a login can't try email after email). Counted in
  # Rails.cache (shared between processes when the app's cache is: Solid
  # Cache, Redis, ...); a process-local store when it is the null store.
  def reset_throttled?
    throttle_store.read(reset_failures_key, raw: true).to_i >= VueScaffold::Security.lockout_attempts
  end

  THROTTLE_FALLBACK = ActiveSupport::Cache::MemoryStore.new

  # Emails a reset token (valid reset_password_expiry), unless one is still
  # current or guessing stopped them for a while
  def send_reset_token(user)
    VueScaffold::Audit.set(user_id: user.id, user_login: user.login, ip_address: ip)
    locked = Time.now.to_i - user.timestamps['reset_locked'].to_i <= VueScaffold::Security.lockout_expiry.to_i
    current = user.tokens['reset'].present? && Time.now.to_i - user.timestamps['reset'].to_i <= VueScaffold::Security.reset_password_expiry.to_i
    unless locked || current
      user.tokens['reset'] = SecureRandom.base58(10)
      user.tokens.delete('otp_pending')
      user.timestamps['reset'] = Time.now.to_i
      user.counters['reset_attempts'] = 0
      VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'reset_password_attempt')
      VueScaffold::SecurityMailer.password_reset_notice(Time.now.utc.to_s, user.email, user.login, user.tokens['reset'], *notice_details).deliver_now
    end
    Outcome.new(status: :sent, user: user, data: password_data)
  end

  # A reset token, then a new password: sets it and signs the user in. With
  # the token alone (or a password too short): :needs_password, data saying
  # what comes next (otp_required, or otp_secret to offer one). A user with a
  # one-time password gives a code; enable_otp with a code from otp_secret
  # turns one on. A token guessed wrong lockout_attempts times stops working.
  def reset_password(user, token:, password:, otp: nil, enable_otp: false)
    VueScaffold::Audit.set(user_id: user.id, user_login: user.login, ip_address: ip)
    return Outcome.new(status: :invalid_token, user: user) if user.tokens['reset'].blank? # none asked for, used, or stopped after guessing
    return Outcome.new(status: :expired, user: user) if Time.now.to_i - user.timestamps['reset'].to_i > VueScaffold::Security.reset_password_expiry.to_i
    unless ActiveSupport::SecurityUtils.secure_compare(user.tokens['reset'].to_s, token.to_s)
      user.counters['reset_attempts'] = user.counters['reset_attempts'].to_i + 1
      user.counters['reset_failures'] = user.counters['reset_failures'].to_i + 1
      locked = user.counters['reset_attempts'] >= VueScaffold::Security.lockout_attempts
      if locked
        user.tokens['reset'] = ''
        user.timestamps['reset_locked'] = Time.now.to_i
      end
      VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: locked ? 'reset_locked' : 'reset_failed')
      return Outcome.new(status: :invalid_token, user: user)
    end
    otp_on = user.tokens['otp'].present?
    password = password.to_s
    if password.empty?
      return Outcome.new(status: :needs_password, user: user,
                         data: password_data.merge(otp_required: otp_on, otp_secret: (pending_otp_secret(user) unless otp_on),
                                                   otp_mandatory: (true if !otp_on && VueScaffold::Security.mfa_required?(user))).compact)
    end
    if (error = VueScaffold::Security.password_error(password))
      return Outcome.new(status: :weak_password, user: user, data: { message: error })
    end
    return Outcome.new(status: :same_password, user: user) if user.password_digest && user.try(:authenticate, password)
    if otp_on
      return Outcome.new(status: :locked, user: user) if locked?(user)
      return Outcome.new(status: :otp_required, user: user) if otp.blank?
      return Outcome.new(status: :otp_invalid, user: user) unless otp_sign_in(user, otp)
    elsif !ActiveModel::Type::Boolean.new.cast(enable_otp) && VueScaffold::Security.mfa_required?(user)
      return Outcome.new(status: :otp_setup, user: user, data: { otp_secret: pending_otp_secret(user) }) # (required: turned on here)
    elsif ActiveModel::Type::Boolean.new.cast(enable_otp)
      # turning one-time passwords on: a code from the secret offered proves the app has it
      secret = user.tokens['otp_pending']
      return Outcome.new(status: :otp_invalid, user: user) unless secret.present? && otp_valid?(user, secret, otp)
      user.tokens['otp'] = secret
      @otp_turned_on = true
    end
    user.tokens.delete('otp_pending')
    otp_turned_on_notice(user) if @otp_turned_on
    user.counters['reset_attempts'] = 0
    user.counters['password_attempts'] = 0 # (else one wrong password locks it again)
    user.counters['otp_attempts'] = 0
    user.force_password_change = false
    user.password = password
    user.timestamps['locked'] = 0
    user.tokens['reset'] = ''
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'reset_password_success')
    VueScaffold::SecurityMailer.password_update_notice(Time.now.utc.to_s, user.email, user.login, *notice_details).deliver_later
    end_other_sessions!(user) # a new password: signed out everywhere else
    start_session!(user, 'local')
    Outcome.new(status: :ok, user: user)
  end

  # Single sign-on, back from the provider: 'ok' (signed in), 'noconsent',
  # 'failed', 'unknown' or 'disabled'
  def single_sign_on(params)
    attempt = VueScaffold::SSO.finish!(session, params[:state])
    return 'noconsent' if attempt && params[:error].present? # refused at the provider
    return 'failed' unless attempt && params[:code].present? # no attempt of ours, or another state
    claims = begin
      VueScaffold::SSO.provider(attempt.provider).claims(params[:code].to_s, @request, attempt) # (the provider it started with)
    rescue VueScaffold::SSO::Error, SocketError, SystemCallError, Timeout::Error, JSON::ParserError => e
      VueScaffold.debug("single sign-on refused: #{e.class}: #{e.message}")
      nil
    end
    return 'failed' unless claims.is_a?(Hash)
    if attempt.confirm.present? # (confirming it's them, not signing in)
      return 'stale' unless VueScaffold::SSO.fresh_sign_in?(claims, attempt)
      return sso_confirm(attempt.confirm, claims, attempt.provider)
    end
    if attempt.link.present? # (connecting a signed-in user's account, not signing in)
      result = sso_link(attempt.link, claims, attempt.provider)
      VueScaffold::SSO.keep_claims!(claims, attempt.provider) if result == 'linked'
      return result
    end
    VueScaffold::Audit.set(ip_address: ip, operator: nil)
    # started from an app's frontend (vs_sso): its options in force (one
    # since gone: refused, never the defaults instead)
    frontend = VueScaffold::SSO.frontend(attempt.frontend) if attempt.frontend.present?
    return 'failed' if attempt.frontend.present? && frontend.nil?
    user = VueScaffold::SSO.with_frontend(frontend) { VueScaffold::SSO.user_for(claims, @request, attempt.provider) }
    VueScaffold::SSO.keep_claims!(claims, attempt.provider) if user.is_a?(VueScaffold::User) # (the account it signed in with)
    return 'unknown' unless user.is_a?(VueScaffold::User)
    return 'unknown' if user.immutable # (a kiosk user signs in with its password only, whatever an app's sso_user picks)
    return 'disabled' unless user.enabled
    VueScaffold.debug("single sign-on: amr #{Array(claims['amr']).inspect}")
    setup = user.tokens['otp'].to_s.empty? && VueScaffold::Security.mfa_required?(user)
    if (user.tokens['otp'].to_s.length > 0 || setup) && !VueScaffold::SSO.second_factor?(claims)
      # the user's own one-time password (or one to set up, when required),
      # unless the provider asked for a second factor itself: the sign-in
      # waits for the code
      renew! # a half sign-in: never in a session someone else may hold the id of
      session[:vs_pending_login] = { 'user_id' => user.id, 'at' => Time.now.to_i, 'sso' => true, 'provider' => attempt.provider,
                                     'identity' => VueScaffold::SSO.identity_for(claims, attempt.provider)&.id }
      return setup ? 'otp_setup' : 'otp_required'
    end
    @sso_identity = VueScaffold::SSO.identity_for(claims, attempt.provider) # (an app's sso_user may pick a user without one)
    sso_signed_in(user, attempt.provider)
    'ok'
  end

  # Confirming it's them (before connecting another account, setting a first
  # password, or a new one without the current) with an account the
  # signed-in user connected before: 'confirmed'; 'not_yours' for any other
  # account (nothing changes)
  def sso_confirm(user_id, claims, key)
    identity = VueScaffold::SSO.identity_for(claims, key)
    return 'not_yours' unless identity && identity.user_id.to_s == user_id.to_s && session[:user_id].to_s == user_id.to_s
    confirmed!
    'confirmed'
  end

  # Connecting the provider's account to the user signed in (the one who
  # started it, still signed in here): 'linked'; 'taken' when the account is
  # another user's; 'failed' otherwise. The user proves both: their own
  # sign-in here, and the provider's.
  # ('exists': the user has another account of that provider: disconnect it first)
  # An account another user holds: 'taken', unless that user is empty and
  # config.sso_adopt_empty_users: the account moves here (VueScaffold::SSO.adopt!)
  def sso_link(user_id, claims, key = nil)
    user = VueScaffold::User.find_by(id: user_id, enabled: true, immutable: false)
    account = VueScaffold::SSO.account(claims, key)
    return 'failed' unless user && account && session[:user_id].to_s == user.id.to_s
    found = VueScaffold::Identity.find_by(issuer: account[0], subject: account[1])
    if found
      return 'linked' if found.user_id == user.id
      VueScaffold::Audit.set(operator: nil, ip_address: ip, user_id: user.id, user_login: user.login)
      return VueScaffold::SSO.adopt!(found, user, key, VueScaffold::SSO.email_from(claims, key)) ? 'linked' : 'taken'
    end
    return 'exists' if user.identities.exists?(issuer: account[0])
    VueScaffold::Audit.set(operator: nil, ip_address: ip, user_id: user.id, user_login: user.login)
    VueScaffold::SSO.link!(user, account[0], account[1], VueScaffold::SSO.key_for(key), VueScaffold::SSO.email_from(claims, key))
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'sso_linked', meta: VueScaffold::SSO.audit_meta(key))
    'linked'
  end

  # A single sign-on that checked out (and its code, when one was asked):
  # the session, and what the user record keeps of it
  # (provider: its key; the audit: "Login via single sign-on (<its name>)", the name as it is now)
  def sso_signed_in(user, provider = nil)
    identity = @sso_identity
    start_session!(user, 'sso')
    if identity # (its sessions end when it is removed; when it was last used, from where)
      session[:vs_identity_id] = identity.id
      VueScaffold.trusted_write { VueScaffold::Audit.disable { identity.update_columns(last_used_at: Time.now, last_used_ip: ip) } }
    end
    user.ips['sso'] = ip
    user.ips['sso_history'] ||= []
    user.ips['sso_history'] << ip unless user.ips['sso_history'].include?(ip)
    user.counters['sso'] = user.counters['sso'].to_i + 1
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    VueScaffold::Audit.set(operator: nil, ip_address: ip, user_id: user.id, user_login: user.login)
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'login_sso',
                                meta: VueScaffold::SSO.audit_meta(provider)) # (its name written then: fixed)
  end

  # The user whose password, or single sign-on, checked out moments before,
  # waiting for the code (sso: which of them), or nil
  PENDING_TTL = 10.minutes

  def pending_sign_in(sso:)
    pending = session[:vs_pending_login]
    return nil unless pending.is_a?(Hash) && Time.now.to_i - pending['at'].to_i <= PENDING_TTL && !!pending['sso'] == sso
    VueScaffold::User.find_by(id: pending['user_id'], enabled: true)
  end

  # Where a sign-in goes on the sign-in pages: the page that sent the user
  # there (a path of this site, never a sign-in page), else
  # config.after_login_path, else /
  def after_sign_in_path
    path = destination_after_sign_in
    return path unless offer_trust?
    session[:vs_trust_return] = path # ("Stay signed in on this device?" first, then there)
    Rails.application.routes.url_helpers.vue_scaffold_login_remember_path(locale: I18n.locale)
  end

  def destination_after_sign_in
    login_page = Rails.application.routes.url_helpers.vue_scaffold_login_path(locale: I18n.locale)
    back = self.class.local_path(session.delete(:vs_return_to))
    return back if back && (!back.start_with?(login_page) || self.class.sso_step_path?(back)) # (connecting an account, after confirming it's them)
    configured = VueScaffold.config.after_login_path
    configured = configured.call(@controller) if configured.respond_to?(:call)
    self.class.local_path(configured) || '/'
  end

  # Whether to ask "Stay signed in on this device?": trusted devices on, a
  # user signed in by password, code or single sign-on just now (not a
  # remembered device), not a kiosk user, not simulating, not asked yet this
  # session, and this browser not remembered for them already
  def offer_trust? = !session[:vs_trust_asked] && may_trust?

  # This session may remember its browser: signed in just now on the sign-in
  # pages (never by a device, nor someone holding an old session), as a user
  # who may stay signed in, on a browser not remembered for them already
  def may_trust?
    return false unless VueScaffold::TrustedDevice.enabled? && session[:user_id] && !session[:simulated_user_id]
    return false if session[:auth] == 'device' || !recently_signed_in?
    user = VueScaffold::User.find_by(id: session[:user_id], enabled: true)
    return false if user.nil? || user.immutable
    device = VueScaffold::TrustedDevice.from(@controller)
    !(device && device.user_id == user.id)
  end

  # A remembered device's token in the request: a new session for its user,
  # no password or code (VueScaffold::Authentication, when there's none);
  # the user, or nil
  def resume_device
    device = VueScaffold::TrustedDevice.from(@controller) or return nil
    user = device.user
    start_session!(user, 'device')
    VueScaffold.trusted_write do # (the system's: no user yet to judge it by)
      device.used!(@controller)
      VueScaffold::Audit.set(operator: nil, ip_address: ip, user_id: user.id, user_login: user.login)
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'login_device',
                                  meta: VueScaffold::TrustedDevice.audit_meta(@controller.try(:request)&.user_agent, device)) # (which device: as its browser says now, fixed)
    end
    user
  end

  # A new session id, keeping the session's data (a sign-in step about to
  # be kept in it: never in a session someone else may hold the id of)
  def renew!
    data = session.to_hash.except('session_id')
    @controller.send(:reset_session)
    data.each { |key, value| session[key] = value }
  end

  # Signs the user out of every session but this request's (their sockets dropped)
  def end_other_sessions!(user)
    current = session_id
    sessions = ActiveRecord::SessionStore::Session.where("data->>'user_id' = ?", user.id.to_s)
    sessions = sessions.where.not(session_id: current) if current
    ids = sessions.pluck(:session_id)
    VueScaffold::Cable.disconnect_sessions(ids)
    sessions.delete_all
    token = @controller.send(:cookies)[VueScaffold::TrustedDevice::COOKIE]
    VueScaffold::TrustedDevice.revoke!(user.id, except: token.present? ? VueScaffold::TrustedDevice.digest(token) : nil) # (this device stays)
  end

  # Signs the session out (it ends a simulation first when one is active:
  # returns :simulation then) and drops its sockets
  def sign_out!
    return :simulation if session.delete(:simulated_user_id)
    VueScaffold::TrustedDevice.forget!(@controller) # (signing out on a remembered device: it is forgotten)
    old = session_id
    renew_session!
    VueScaffold::Cable.disconnect_sessions(old) if old
    :signed_out
  end

  # The browser's new session, signed in (the old one's sockets dropped:
  # they reconnect with the new session)
  def start_session!(user, auth)
    old = session_id
    renew_session!
    session[:auth] = auth
    session[:user_id] = user.id
    session[:login] = user.login
    session[:name] = user.name
    session[:timestamp] = Time.now.to_i
    session[:signed_in_at] = Time.now.to_i # (a sign-in, not activity: connecting an account asks a recent one)
    VueScaffold::Cable.disconnect_sessions(old, reconnect: true) if old
  end

  # Whether the session signed in moments ago (connecting a single sign-on
  # account needs it: someone at an unlocked screen can't add their own)
  RECENT_SIGN_IN = 10.minutes
  def recently_signed_in? = Time.now.to_i - session[:signed_in_at].to_i <= RECENT_SIGN_IN.to_i

  # Signed in, or confirmed it's them, in the last RECENT_SIGN_IN: what
  # connecting an account and setting a first password ask for
  def recently_verified? = recently_signed_in? || Time.now.to_i - session[:vs_confirmed_at].to_i <= RECENT_SIGN_IN.to_i

  # "Confirm it's you" with the password (the session stays as it is): :ok,
  # :invalid (counted towards the lockout, as at sign-in), :locked
  def confirm_password(user, password)
    return :locked if locked?(user)
    unless user.password_digest
      BCrypt::Password.new(self.class.dummy_digest).is_password?(password.to_s)
      return :invalid
    end
    unless user.authenticate(password.to_s)
      failed_password(user)
      return locked?(user.reload) ? :locked : :invalid
    end
    if user.counters['password_attempts'].to_i > 0 # (right: the wrong ones before count no more, as at sign-in)
      user.counters['password_attempts'] = 0
      VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    end
    confirmed!
    :ok
  end

  def confirmed! = session[:vs_confirmed_at] = Time.now.to_i

  # Whether they confirmed it's them (Confirm it's you: a password, a passkey,
  # a provider's sign-in) in the last RECENT_SIGN_IN: not a sign-in alone
  def recently_confirmed? = Time.now.to_i - session[:vs_confirmed_at].to_i <= RECENT_SIGN_IN.to_i

  # ---- a signed-in user's own security, for an app's own screens (the
  # profile dialog sets the password itself) ----

  # A new password of the user's own: with the current one (a wrong one
  # counts towards the lockout, as at sign-in; a user without one: signed
  # in or confirmed in the last RECENT_SIGN_IN). :ok (their other sessions
  # end, this one stays; they're told by email), :locked, :invalid (the
  # current one), :reauthenticate, :mismatch, :same, or the rules' message
  # (a String) for a new one they don't meet
  # (the current password not remembered: none needed once they've just
  # confirmed it's them another way, a passkey or a provider's sign-in)
  def change_own_password(user, current:, password:, confirmation:)
    return :locked if locked?(user)
    if user.password_digest.present?
      if current.to_s.empty? && recently_confirmed?
        # (confirmed: no current password asked)
      elsif !BCrypt::Password.new(user.password_digest).is_password?(current.to_s)
        self.class.count_password_failure(VueScaffold::User.unscoped.find(user.id))
        return locked?(user.reload) ? :locked : :invalid
      end
      return :same if BCrypt::Password.new(user.password_digest).is_password?(password.to_s)
    elsif !recently_verified?
      return :reauthenticate
    end
    return :mismatch unless password.to_s == confirmation.to_s
    error = VueScaffold::Security.password_error(password.to_s)
    return error if error
    user.own_password_confirmed = true
    user.password = password.to_s
    user.password_confirmation = confirmation.to_s
    user.counters['password_attempts'] = 0
    return user.errors.full_messages.to_sentence.presence || :invalid unless VueScaffold.trusted_write { user.save }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'password_changed')
    VueScaffold::SecurityMailer.password_update_notice(Time.now.utc.to_s, user.email, user.login, *notice_details).deliver_later
    :ok
  end

  # The secret to turn one-time passwords on with, by choice (this
  # session's own, as at sign-in); nil when the user has one already
  def own_otp_secret(user) = user.tokens['otp'].to_s.empty? ? session_otp_secret(user) : nil

  # A code from own_otp_secret turns it on (the user told by email): :ok,
  # :invalid (counted as a wrong code), :already
  def turn_on_own_otp(user, code)
    return :already if user.tokens['otp'].to_s.length > 0
    return :locked if locked?(user)
    otp_enable(user, code.to_s, session_otp_secret(user)) ? :ok : :invalid
  end

  # A code from it turns the user's one-time password off (the user told by
  # email; their remembered devices forgotten): :ok, :invalid, :off, or
  # :required when the site asks one of them (session_mfa_required)
  def turn_off_own_otp(user, code)
    return :off if user.tokens['otp'].to_s.empty?
    return :required if VueScaffold::Security.mfa_required?(user)
    return :locked if locked?(user)
    return :invalid unless otp_sign_in(user, code.to_s)
    user.tokens.delete('otp')
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'otp_disabled')
    VueScaffold::SecurityMailer.sign_in_method_notice(user, I18n.t('security.labels.one_time_password'), added: false).deliver_later
    :ok
  end

  # ---- passkeys (VueScaffold::Passkeys) ----

  # Signing in with a passkey: the options the browser asks its device with
  def passkey_options = VueScaffold::Passkeys.sign_in_options(session, @request)

  # The device's answer: signed in (no password, no one-time code: the
  # passkey and the device's own check are the two factors), or :invalid (an
  # unknown or forged passkey, an expired challenge), :disabled, :locked.
  # A kiosk (immutable) user signs in with a password only.
  def passkey_sign_in(credential, hints = nil)
    passkey, sign_count = VueScaffold::Passkeys.sign_in!(session, @request, credential)
    user = passkey.user
    return Outcome.new(status: :invalid) unless user && !user.immutable
    return Outcome.new(status: :disabled, user: user) unless user.enabled
    return Outcome.new(status: :locked, user: user) if locked?(user)
    passkey.used!(sign_count, ip)
    user.ips['passkey'] = ip
    user.counters['passkey'] = user.counters['passkey'].to_i + 1
    user.timestamps['login'] = Time.now.to_i
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    start_session!(user, 'passkey')
    VueScaffold::Audit.set(operator: nil, ip_address: ip, user_id: user.id, user_login: user.login)
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'login_passkey',
                                meta: VueScaffold::TrustedDevice.audit_meta(@request.user_agent, nil, hints).merge('passkey' => passkey.name, 'passkey_id' => passkey.id)) # (which device: as its browser says now, fixed)
    Outcome.new(status: :ok, user: user)
  rescue VueScaffold::Passkeys::Error => e
    VueScaffold.debug("passkey sign-in refused: #{e.message}")
    Outcome.new(status: :invalid)
  end

  # Confirming it's them with one of their passkeys (instead of a password
  # or a provider's sign-in): the options for their device (nil: none)
  def own_passkey_confirm_options(user)
    user.passkeys.exists? ? VueScaffold::Passkeys.confirm_options(user, session, @request) : nil
  end

  # ... and the device's answer: confirmed for RECENT_SIGN_IN (:ok), or
  # :invalid (not theirs, forged, expired), :locked
  def confirm_with_passkey(user, credential)
    return :locked if locked?(user)
    passkey, sign_count = VueScaffold::Passkeys.confirm!(user, session, @request, credential)
    passkey.used!(sign_count, ip)
    confirmed!
    :ok
  rescue VueScaffold::Passkeys::Error => e
    VueScaffold.debug("passkey confirmation refused: #{e.message}")
    :invalid
  end

  # Adding a passkey of their own: the options for their device, once
  # they've confirmed it's them (signed in or confirmed in the last 10
  # minutes); else nil
  def own_passkey_options(user)
    return nil unless recently_verified?
    VueScaffold::Passkeys.registration_options(user, session, @request)
  end

  # The device's new passkey, kept (the user told by email): :ok, or
  # :reauthenticate (not confirmed lately), :invalid (refused or expired),
  # :exists (that passkey is someone's already)
  def add_own_passkey(user, credential, hints = nil)
    return :reauthenticate unless recently_verified?
    passkey = VueScaffold::Passkeys.register!(user, session, @request, credential, hints)
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'passkey_added',
                                meta: VueScaffold::TrustedDevice.audit_meta(@request.user_agent, nil, hints).merge('passkey' => passkey.name, 'passkey_id' => passkey.id))
    VueScaffold::SecurityMailer.sign_in_method_notice(user, I18n.t('security.labels.passkey'), added: true).deliver_later
    :ok
  rescue VueScaffold::Passkeys::Error => e
    VueScaffold.debug("passkey not added: #{e.message}")
    e.message == 'exists' ? :exists : :invalid
  end


  # The link the QR code holds (otpauth://): the site's title as issuer and label
  def self.otp_uri(login, secret)
    issuer = VueScaffold.otp_issuer
    "otpauth://totp/#{ERB::Util.url_encode(issuer)}:#{ERB::Util.url_encode(login)}?secret=#{ERB::Util.url_encode(secret)}&issuer=#{ERB::Util.url_encode(issuer)}"
  end

  # The QR code an authenticator app scans for a secret, as inline SVG:
  # made here, the secret never leaves the page
  # (filed under VueScaffold.otp_issuer, the site's title: never its host name, which says little in the app)
  def self.otp_qr_svg(_host, login, secret)
    uri = otp_uri(login, secret)
    require 'rqrcode_core'
    qr = RQRCodeCore::QRCode.new(uri, level: :m)
    size = qr.modules.size
    cells = qr.modules.each_with_index.flat_map do |row, y|
      row.each_with_index.filter_map { |dark, x| "M#{x + 4},#{y + 4}h1v1h-1z" if dark }
    end
    %(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{size + 8} #{size + 8}" width="200" height="200" role="img" aria-label="QR code" shape-rendering="crispEdges"><rect width="100%" height="100%" fill="#fff"/><path fill="#000" d="#{cells.join}"/></svg>)
  end

  # Where connecting the user's account of a provider starts (the provider's
  # own sign-in, then back to return_to), or nil until they've signed in or
  # confirmed it's them in the last RECENT_SIGN_IN (Confirm it's you first)
  def own_sso_link_path(key, return_to: nil)
    return nil unless recently_verified? && VueScaffold::SSO.key?(key)
    query = { link: 1, step: self.class.step_token(session), return_to: self.class.local_path(return_to) }.compact
    query[:provider] = key unless key == VueScaffold::SSO::DEFAULT_KEY
    Rails.application.routes.url_helpers.vue_scaffold_login_sso_path(locale: I18n.locale, **query)
  end

  # A path the sign-in pages go back to that is theirs: connecting an
  # account, or confirming it's them first (/login/sso?...link= / confirm=)
  # A token of the session's own, which the profile's Connect and the
  # Confirm it's you links carry: starting a connect or a confirmation takes
  # it, so a link from another site can't start (or chain) them.
  def self.step_token(session) = (session[:vs_step_token] ||= SecureRandom.urlsafe_base64(24))

  def self.step_token?(session, token)
    session[:vs_step_token].present? && ActiveSupport::SecurityUtils.secure_compare(session[:vs_step_token].to_s, token.to_s)
  end

  def self.sso_step_path?(path)
    login_page = Rails.application.routes.url_helpers.vue_scaffold_login_path(locale: I18n.locale)
    !!(path&.start_with?("#{login_page}/sso?") && path.match?(/[?&](link|confirm)=/))
  end

  private

  # What a new session keeps of the old: the page to go back to, and what
  # RequestContext noted of this request (the Sessions screen shows it)
  KEPT = %i[vs_return_to ip_address client url].freeze

  def renew_session!
    kept = KEPT.to_h { |key| [ key, session[key] ] }.compact
    @controller.send(:reset_session)
    kept.each { |key, value| session[key] = value }
  end

  def session = @controller.session

  def throttle_store = Rails.cache.is_a?(ActiveSupport::Cache::NullStore) ? THROTTLE_FALLBACK : Rails.cache
  def reset_failures_key = "vue_scaffold/reset_failures/#{ip}"
  def immutable_failures_key = "vue_scaffold/immutable_failures/#{ip}"

  # Immutable users are never locked (an attacker could lock a kiosk out):
  # their wrong passwords count against the IP address instead, which gets
  # no more tries at them until lockout_expiry has passed
  def immutable_throttled?
    throttle_store.read(immutable_failures_key, raw: true).to_i >= VueScaffold::Security.lockout_attempts
  end

  def reset_failed!
    throttle_store.increment(reset_failures_key, 1, expires_in: VueScaffold::Security.lockout_expiry)
  end
  # A wrong password for a login nobody has, counted as a real login's are
  # (failed_password): after lockout_attempts the name is locked for
  # lockout_expiry, and its count stays, so one more failure locks it again,
  # as it would a real login's. Kept by the name's digest for a while.
  UNKNOWN_LOGIN_MEMORY = 30.days

  def unknown_login_failed(login)
    key = "vue_scaffold/unknown_login/#{Digest::SHA256.hexdigest(login.to_s.downcase)}"
    entry = throttle_store.read(key) || {}
    return :locked if Time.now.to_i - entry['locked'].to_i < VueScaffold::Security.lockout_expiry.to_i
    attempts = entry['attempts'].to_i + 1
    locked = attempts >= VueScaffold::Security.lockout_attempts ? Time.now.to_i : entry['locked'].to_i
    throttle_store.write(key, { 'attempts' => attempts, 'locked' => locked }, expires_in: UNKNOWN_LOGIN_MEMORY)
    :unknown
  end

  def ip = @request.remote_ip.to_s
  def notice_details = [ @request.referer, ip, @request.env['HTTP_USER_AGENT'], I18n.locale.to_s ]
  def locked?(user) = self.class.locked?(user)

  # the stored id of the session (what its sockets are identified by)
  def session_id
    id = session.id
    id.respond_to?(:private_id) ? id.private_id : id&.to_s.presence
  end

  # A password that checked out: the sign-in recorded, then the session,
  # unless the user must change the password first (a reset token for it)
  def signed_in(user)
    reset_token = nil
    unless user.immutable
      user.ips['login_history'] ||= []
      VueScaffold::SecurityMailer.login_notice(Time.now.utc.to_s, user.email, user.login, *notice_details).deliver_later unless user.tokens['otp'].to_s.length > 0 || user.ips['login_history'].include?(ip)
      user.ips['login'] = ip
      user.counters['login'] = user.counters['login'].to_i + 1
      user.counters['otp_attempts'] = 0
      user.counters['password_attempts'] = 0
      user.counters['reset_attempts'] = 0
      user.ips['login_history'] << ip unless user.ips['login_history'].include?(ip)
      user.timestamps['login'] = Time.now.to_i
      user.timestamps['locked'] = 0
      user.tokens['reset'] = ''
      if user.force_password_change
        reset_token = SecureRandom.base58(10)
        user.tokens['reset'] = reset_token
        user.timestamps['reset'] = Time.now.to_i
        user.tokens['otp_pending'] = ROTP::Base32.random if user.tokens['otp'].blank?
      end
      VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'login_success')
    end
    if reset_token
      return Outcome.new(status: :password_change, user: user,
                         data: { reset_password_token: reset_token, email: user.email, otp_secret: user.tokens['otp_pending'] })
    end
    start_session!(user, 'local')
    Outcome.new(status: :ok, user: user)
  end

  def failed_password(user)
    return throttle_store.increment(immutable_failures_key, 1, expires_in: VueScaffold::Security.lockout_expiry) if user.immutable
    self.class.count_password_failure(user)
  end

  public

  # Whether the user's account is locked by wrong passwords or codes
  def self.locked?(user) = Time.now.to_i - user.timestamps['locked'].to_i < VueScaffold::Security.lockout_expiry.to_i

  # A wrong password counted towards the user's lockout (the sign-in's, and
  # the profile's current password), locking it at lockout_attempts
  def self.count_password_failure(user)
    user.counters['password_attempts'] = user.counters['password_attempts'].to_i + 1
    user.counters['password_failures'] = user.counters['password_failures'].to_i + 1
    locked = user.counters['password_attempts'].to_i >= VueScaffold::Security.lockout_attempts
    user.timestamps['locked'] = Time.now.to_i if locked
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: locked ? 'locked_password' : 'failed_password')
  end

  private

  # The one-time password secret offered at sign-in, when one is required:
  # made here (never by the browser), kept in this session (a new session, a
  # new secret), gone once turned on or signed in
  def session_otp_secret(user)
    pending = session[:vs_otp_setup]
    return pending['secret'] if pending.is_a?(Hash) && pending['user_id'].to_s == user.id.to_s && pending['secret'].present?
    session[:vs_otp_setup] = { 'user_id' => user.id.to_s, 'secret' => ROTP::Base32.random }
    session[:vs_otp_setup]['secret']
  end

  # The one-time password secret offered while a password is (re)set (behind
  # the emailed reset token), made here (never by the browser) and kept
  # until it is turned on or a new reset starts.
  def pending_otp_secret(user)
    return user.tokens['otp_pending'] if user.tokens['otp_pending'].present?
    user.tokens['otp_pending'] = ROTP::Base32.random
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    user.tokens['otp_pending']
  end

  # A code from the user's own one-time password, counted like a sign-in:
  # wrong codes add up to the lockout.
  def otp_sign_in(user, code)
    return true if otp_valid?(user, user.tokens['otp'], code)
    user.counters['otp_failures'] = user.counters['otp_failures'].to_i + 1
    user.counters['otp_attempts'] = user.counters['otp_attempts'].to_i + 1
    locked = user.counters['otp_attempts'] >= VueScaffold::Security.lockout_attempts
    user.timestamps['locked'] = Time.now.to_i if locked
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: locked ? 'locked_one_time_password' : 'failed_one_time_password')
    false
  end

  # A code from the secret offered at sign-in (session_otp_secret) turns the
  # user's one-time password on, and the user is told by email; a wrong code
  # counts like a wrong sign-in code
  def otp_enable(user, code, secret)
    return otp_sign_in(user, nil) unless secret.present? && otp_valid?(user, secret, code)
    user.tokens['otp'] = secret
    user.tokens.delete('otp_pending')
    session.delete(:vs_otp_setup)
    VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'otp_enabled')
    otp_turned_on_notice(user)
    true
  end

  # A one-time password just turned on: the user told (someone who set it up
  # with their password alone shows up here)
  def otp_turned_on_notice(user)
    VueScaffold::SecurityMailer.sign_in_method_notice(user, I18n.t('security.labels.one_time_password'), added: true).deliver_later
  end

  # A current code (30 s either side) not used before: each code works once.
  # Under a row lock on the primary: two requests sent together with one
  # code, to one node or two, can't both pass (no primary within the
  # timeout: under this node's lock, as on one server).
  def otp_valid?(user, secret, code)
    return false if secret.blank? || code.blank?
    VueScaffold::Replication.on_primary(or_here: true) do
      user.lock!
      at = ROTP::TOTP.new(secret.to_s, issuer: @request.host).verify(code.to_s, drift_behind: 30, drift_ahead: 30, after: user.timestamps['otp_used'].presence&.to_i)
      next false unless at
      user.timestamps['otp_used'] = at
      VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
      true
    end
  end
end
