# Login/session policy, read from the platform's Configuration settings.
module VueScaffold::Security
  module_function

  def lockout_attempts = VueScaffold::Configuration.int('session_lockout_attempts', 10)
  def lockout_expiry = VueScaffold::Configuration.int('session_lockout_expiry', 5).minutes
  def password_minimum_length = VueScaffold::Configuration.int('session_password_minimum_length', 8)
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
