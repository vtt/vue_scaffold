# Login/session policy, read from the platform's Configuration settings.
module VueScaffold::Security
  module_function

  def lockout_attempts = VueScaffold::Configuration.int('session_lockout_attempts', 10)
  def lockout_expiry = VueScaffold::Configuration.int('session_lockout_expiry', 5).minutes
  def password_minimum_length = VueScaffold::Configuration.int('session_password_minimum_length', 8)
  def reset_password_expiry = VueScaffold::Configuration.int('session_reset_password_expiry', 10).minutes
  def expiry = VueScaffold::Configuration.int('session_expiry', 720).minutes
  def timeout = VueScaffold::Configuration.int('session_timeout', 120).minutes

  # Where the login dialog starts a single sign-on (a popup), when config.sso
  # is set: GET /sessions/sso, which redirects to the provider.
  def sso_url(_request = nil)
    return nil unless VueScaffold::SSO.enabled?
    Rails.application.routes.url_helpers.sso_sessions_path(locale: I18n.locale)
  end
end
