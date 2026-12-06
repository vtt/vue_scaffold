# Login/session policy, read from the platform's Configuration settings.
module VueScaffold::Security
  module_function

  def lockout_attempts = VueScaffold::Configuration.int('session_lockout_attempts', 10)
  def lockout_expiry = VueScaffold::Configuration.int('session_lockout_expiry', 5).minutes
  def password_minimum_length = VueScaffold::Configuration.int('session_password_minimum_length', 8)
  # what a password must hold besides its length (session_password_complexity):
  # 0 nothing more, 1 letters and digits, 2 upper and lower case letters and
  # digits, 3 those and a symbol
  def password_complexity = VueScaffold::Configuration.int('session_password_complexity', 1).clamp(0, 3)
  # who signs in with a one-time password too (session_mfa_required): 0
  # nobody asked, 1 site admins, 2 also group managers and group admins, 3
  # every user (kiosk users excepted: shared, they keep none)
  def mfa_required_level = VueScaffold::Configuration.int('session_mfa_required', 0).clamp(0, 3)

  # The rules a new password follows, as people read them ("At least 8
  # characters, with letters and digits")
  def password_rules = I18n.t("security.texts.password_rules_#{password_complexity}", minimum: password_minimum_length)

  # Why a new password isn't taken (its rules), or nil. Only spaces never is.
  def password_error(password)
    password = password.to_s
    complexity = password_complexity
    simple = blank_password?(password) || password.length < password_minimum_length ||
             (complexity >= 1 && !(password.match?(/\p{L}/) && password.match?(/\p{N}/))) ||
             (complexity >= 2 && !(password.match?(/\p{Lu}/) && password.match?(/\p{Ll}/))) ||
             (complexity >= 3 && !password.match?(/[^\p{L}\p{N}\s]/))
    I18n.t('security.errors.password_rules', rules: password_rules) if simple
  end

  # nothing but spaces, of any kind (non-breaking, zero-width, ...)
  def blank_password?(password) = password.to_s.gsub(/[[:space:]\u200B-\u200D\u2060\uFEFF]/, '').empty?

  # Whether the user must sign in with a one-time password too (and set one
  # up at sign-in when they have none)
  def mfa_required?(user)
    level = mfa_required_level
    return false if level.zero? || !user.is_a?(VueScaffold::User) || user.immutable
    return true if level >= 3 || user.site_admin?
    level >= 2 && user.role >= VueScaffold::Membership::MANAGER
  end
  def reset_password_expiry = VueScaffold::Configuration.int('session_reset_password_expiry', 10).minutes
  # resetting a forgotten password by email (the session_reset_password_enabled setting)
  def reset_password_enabled? = VueScaffold::Configuration.boolean('session_reset_password_enabled', true)
  def expiry = VueScaffold::Configuration.int('session_expiry', 720).minutes
  def timeout = VueScaffold::Configuration.int('session_timeout', 120).minutes

  # Where the login dialog starts a single sign-on (a popup) with each
  # provider: [{ 'url' => GET /sessions/sso?provider=..., 'label' => ... }],
  # empty without config.sso
  def sso_providers(_request = nil)
    urls = Rails.application.routes.url_helpers
    VueScaffold::SSO.providers.keys.map do |key|
      query = key == VueScaffold::SSO::DEFAULT_KEY ? {} : { provider: key }
      { 'key' => key, 'url' => urls.sso_sessions_path(locale: I18n.locale, **query), 'label' => VueScaffold::SSO.label(key), 'icon' => VueScaffold::SSO.icon(key) }.compact
    end
  end

  # the same as JSON for a header (ASCII: labels in any language escaped)
  def sso_header(request = nil) = JSON.generate(sso_providers(request), ascii_only: true)
end
