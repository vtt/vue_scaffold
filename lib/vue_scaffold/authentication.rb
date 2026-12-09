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
# A frontend of the app's own (a client of its own, not the gem's pages)
# may show only some single sign-on providers, and behave more strictly than
# config.sso's defaults for sign-ins started from it:
#
#   class MailController < ApplicationController
#     vs_sso providers: %w[vis], signup: false, link_email: false
#   end
#
# signup, link_email, accept_unverified_email: only false (a frontend never
# loosens the defaults: they stay the loosest, what the whole site is open
# to; an account connected anywhere signs in everywhere). vs_sso_providers
# gives its providers with sign-in links (back to the page, signed in, or
# with ?sso_error=), vs_sso_link_path(key) where connecting an account starts.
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
    class_attribute :vs_sso_options, instance_writer: false, default: nil
  end

  class_methods do
    # Actions anyone may use, signed in or not (all of them without only:/except:)
    def allow_unauthenticated_access(**options)
      skip_before_action :require_authentication, raise: false, **options
    end

    # This frontend's single sign-on (see above)
    def vs_sso(providers: nil, signup: nil, link_email: nil, accept_unverified_email: nil)
      tighter = { signup: signup, link_email: link_email, accept_unverified_email: accept_unverified_email }.compact
      loose = tighter.reject { |_, value| value == false }
      raise ArgumentError, "vs_sso #{loose.keys.join(', ')}: only false (a frontend tightens config.sso's defaults, never loosens them)" if loose.any?
      self.vs_sso_options = { providers: providers&.map(&:to_s) }.compact.merge(tighter).freeze
      VueScaffold::SSO.register_frontend(controller_path, name)
    end

    # the provider keys this frontend shows
    def vs_sso_provider_keys = VueScaffold::SSO.frontend_provider_keys(vs_sso_options)
  end

  # This frontend's providers: [{ key, label, icon, href }], each link a
  # sign-in through the provider back to return_to (signed in) or to
  # failure_to (return_to unless given) with ?sso_error= (not)
  def vs_sso_providers(return_to: request.path, failure_to: return_to)
    back = VueScaffold::Authenticator.local_path(return_to)
    failed = VueScaffold::Authenticator.local_path(failure_to)
    urls = Rails.application.routes.url_helpers
    self.class.vs_sso_provider_keys.map do |key|
      query = { provider: key, frontend: (controller_path if vs_sso_options), return_to: back, failure_to: failed }.compact
      { key: key, label: VueScaffold::SSO.label(key), icon: VueScaffold::SSO.icon(key), href: urls.vue_scaffold_login_sso_path(locale: I18n.locale, **query) }.compact
    end
  end

  # Where connecting the signed-in user's account of a provider this
  # frontend shows starts (back to return_to), or nil: not one it shows, or
  # not signed in or confirmed lately (Authenticator#own_sso_link_path)
  def vs_sso_link_path(key, return_to: request.path)
    return nil unless self.class.vs_sso_provider_keys.include?(key.to_s)
    VueScaffold::Authenticator.new(self).own_sso_link_path(key.to_s, return_to: return_to)
  end
  private :vs_sso_providers, :vs_sso_link_path # (the controller's own, never actions)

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
