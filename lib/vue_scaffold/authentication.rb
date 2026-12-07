# Requires a signed-in user, for the app's own controllers:
#
#   class ApplicationController < ActionController::Base
#     include VueScaffold::Authentication       # every action from here on
#   end
#
#   class PagesController < ApplicationController
#     allow_unauthenticated_access only: %i[home about]
#   end
#
# A page asked for without a signed-in user (or after the session idled out)
# goes to the sign-in page (LoginsController), then back to the page; a form
# sent then goes there too, then back to the page it came from; other
# requests (JSON, XHR) are answered 401. current_user and signed_in? are
# there for views.
#
# The gem's own controllers include it too, without requiring a user: the
# Vue client signs in with its dialog, in front of the screen it shows, and
# a controller that includes VueScaffold::Controller (an app's scaffold HTTP
# routes) checks each model's permissions itself (public models are open).
#
# For every request: a session expires after the configured idle timeout
# (immutable users never expire), and a user forced to change their password
# counts as signed out until they do. Response headers tell the Vue client
# how to sign in when the session is not authenticated.
module VueScaffold::Authentication
  extend ActiveSupport::Concern

  included do
    include VueScaffold::RequestContext unless include?(VueScaffold::RequestContext) # (current_user)
    around_action :around_authentication
    before_action :require_authentication
    helper_method :signed_in? if respond_to?(:helper_method)
  end

  class_methods do
    # Actions anyone may use, signed in or not (all of them without only:/except:)
    def allow_unauthenticated_access(**options)
      skip_before_action :require_authentication, raise: false, **options
    end
  end

  def signed_in? = current_user.present?

  private

  def around_authentication
    timeout = VueScaffold::Security.timeout.to_i
    authenticated_session = current_user.try(:immutable) || (current_user && (Time.now.to_i - session[:timestamp].to_i <= timeout))
    authenticated_session = false if session[:auth] == 'local' && current_user.try(:force_password_change) && !current_user.immutable
    # none (or timed out): a remembered device's token signs this browser in again
    if !authenticated_session && !session[:simulated_user_id] && (user = VueScaffold::Authenticator.new(self).resume_device)
      @current_user = user
      authenticated_session = true
    end
    if authenticated_session
      response.headers['vs-session-login'] = current_user.login
      response.headers['vs-session-timeout'] = timeout.to_s
      VueScaffold::Audit.set(operator: nil, user_id: current_user.id, user_login: current_user.login)
    else
      response.headers['vs-session-url'] = Rails.application.routes.url_helpers.sessions_path(locale: I18n.locale)
      response.headers['vs-session-sso'] = VueScaffold::Security.sso_header(request) # [{ key, url, label }], ASCII
      response.headers['vs-session-reset-password'] = Rails.application.routes.url_helpers.reset_password_sessions_path(locale: I18n.locale)
      session[:user_id] = nil
      @current_user = nil
    end
    yield
    session[:timestamp] = Time.now.to_i
  end

  def require_authentication
    return if current_user
    return if is_a?(VueScaffold::Controller) # its own checks, per model (whatever order the modules came in)
    vs_request_authentication
  end

  # To the sign-in page and back: a page asked for, or (a form sent) the
  # page of this site it came from; 401 for the rest
  def vs_request_authentication
    return head(:unauthorized) unless request.format.html? && !request.xhr?
    back = request.get? ? request.fullpath : vs_referer_path
    session[:vs_return_to] = back if back
    redirect_to Rails.application.routes.url_helpers.vue_scaffold_login_path(locale: I18n.locale), status: :see_other
  end

  def vs_referer_path
    uri = URI.parse(request.referer.to_s)
    return nil unless uri.host == request.host
    VueScaffold::Authenticator.local_path(uri.request_uri)
  rescue URI::InvalidURIError
    nil
  end
end
