# Login/session policy, read from the platform's Configuration settings.
module VueScaffold::Security
  module_function

  def lockout_attempts = ::Configuration.int('session_lockout_attempts', 10)
  def lockout_expiry = ::Configuration.int('session_lockout_expiry', 5).minutes
  def password_minimum_length = ::Configuration.int('session_password_minimum_length', 8)
  def reset_password_expiry = ::Configuration.int('session_reset_password_expiry', 10).minutes
  def expiry = ::Configuration.int('session_expiry', 720).minutes
  def timeout = ::Configuration.int('session_timeout', 120).minutes

  # Where the login dialog starts a single sign-on (a popup), when config.sso
  # is set: GET /sessions/sso, which redirects to the provider.
  def sso_url(_request = nil)
    return nil unless VueScaffold::SSO.enabled?
    Rails.application.routes.url_helpers.sso_sessions_path(locale: I18n.locale)
  end
end
