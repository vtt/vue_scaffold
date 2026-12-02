# Session checks for scaffold controllers: a session expires after the
# configured idle timeout (immutable users never expire), and users forced to
# change their password are treated as logged out. Response headers tell the
# client how to log in when the session is not authenticated.
module VueScaffold::Authentication
  extend ActiveSupport::Concern

  included do
    around_action :around_authentication
  end

  private

  def around_authentication
    timeout = VueScaffold::Security.timeout.to_i
    authenticated_session = current_user.try(:immutable) || (current_user && (Time.now.to_i - session[:timestamp].to_i <= timeout))
    authenticated_session = false if session[:auth] == 'local' && current_user.try(:force_password_change)
    if authenticated_session
      response.headers['vs-session-login'] = current_user.login
      response.headers['vs-session-timeout'] = timeout.to_s
      VueScaffold::Audit.set(operator: nil, user_id: current_user.id, user_login: current_user.login)
    else
      response.headers['vs-session-url'] = Rails.application.routes.url_helpers.sessions_path(locale: I18n.locale)
      response.headers['vs-session-sso'] = VueScaffold::Security.sso_url(request)
      response.headers['vs-session-reset-password'] = Rails.application.routes.url_helpers.reset_password_sessions_path(locale: I18n.locale)
      session[:user_id] = nil
      @current_user = nil
    end
    yield
    session[:timestamp] = Time.now.to_i
  end
end
