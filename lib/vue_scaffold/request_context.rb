# Per-request platform context for the host's base controller: current user
# (and the user an admin simulates), locale selection, and the thread data the
# audit trail and authorization read during a request.
#
#   class ApplicationController < ActionController::Base
#     include VueScaffold::RequestContext
#   end
#
# Pages carry their language as the path's first segment (/vi/...): one
# opened without it, in a language not the default, is sent there. A host's
# own pages at fixed paths (an app at /) opt out with
# `self.vs_locale_in_path = false`: shown in the language chosen (the user's,
# else the browser's), never redirected.
module VueScaffold::RequestContext
  extend ActiveSupport::Concern

  included do
    helper_method :current_user
    # a write the person signed in may not make: 403 (VueScaffold::WriteGuard)
    rescue_from(VueScaffold::WriteRefused) { head :forbidden }
    prepend_around_action :setup_session_and_thread_data
    prepend_before_action :set_locale
    class_attribute :vs_locale_in_path, default: true
    # A site admin's Simulate user acts on the gem's screens; a host's own
    # controllers see the person signed in, themselves, unless they opt in
    # (self.vs_simulation = true: current_user.simulated_user then set, and
    # the rules judge as that user).
    class_attribute :vs_simulation, default: false
  end

  # Thread data read by the audit trail and authorization while one request
  # or socket command runs (cleared afterwards, even on errors).
  # Whether a request or socket command is running (its user may be nil: a
  # visitor). Code outside requests (console, jobs) is not restricted.
  def self.active? = !!Thread.current[:vs_request]

  # The browser's time zone (IANA name, e.g. America/Chicago), when it sent
  # one: date-time search values are read in it. Nil: the app's Time.zone.
  def self.time_zone = Thread.current[:vs_time_zone]

  def self.with_request_data(ip:, session:, user: nil, time_zone: nil)
    Thread.current[:vs_time_zone] = (ActiveSupport::TimeZone[time_zone.to_s] if time_zone.present?)
    Thread.current[:audit_data] = { ip_address: ip.to_s }
    Thread.current[:current_session] = session
    Thread.current[:current_user] = user
    Thread.current[:vs_request] = true
    # a plain Hash: a cache store would copy each value on every read
    # (an id list read once per row of a page)
    Thread.current[:request_cache] = {}
    yield
  ensure
    Thread.current[:audit_data] = {}
    Thread.current[:current_session] = nil
    Thread.current[:current_user] = nil
    Thread.current[:vs_request] = nil
    Thread.current[:request_cache] = nil
    Thread.current[:vs_time_zone] = nil
  end

  def current_user
    @current_user ||= VueScaffold::User.signed_in.find_by(id: session[:user_id], enabled: true) if session[:user_id] # (not its picture)
    @current_user.simulated_user = VueScaffold::User.simulation_target(@current_user, session[:simulated_user_id]) if @current_user && vs_simulation && session[:simulated_user_id] # (an admin no more: none)
    Thread.current[:current_user] = @vs_api_user || @current_user # (an API request runs as the token's user)
    @current_user
  end

  def default_url_options(options = {})
    options.merge({ locale: I18n.locale })
  end

  private

  def setup_session_and_thread_data(&block)
    session[:ip_address] = request.remote_ip.to_s
    session[:client] = request.env["HTTP_USER_AGENT"]
    session[:url] = "#{request.base_url}#{request.path}"
    # the person signed in (an API request: the token's user) judges what the request writes
    VueScaffold::RequestContext.with_request_data(ip: request.remote_ip.to_s, session: session, user: @vs_api_user || current_user, time_zone: request.headers['vs-time-zone']) do
      # changes made here: from the session (no socket), by the screen in vs-id
      VueScaffold::Live.with_origin(nil, request.headers['vs-id'], &block)
    end
  end

  def set_locale
    VueScaffold::Translations.prepare!
    VueScaffold::Models::Configuration.seed! # the gem's settings, once
    VueScaffold::AuditPartitions.ensure_daily! # months ahead
    available_locales = I18n.available_locales.map(&:to_s)
    default_locale = nil
    locale = path_locale = params[:locale].to_s
    # no locale in the path: the signed-in user's own language, else the browser's
    locale = VueScaffold.user_locale(current_user, session).to_s if locale.empty?
    if locale.length == 0
      default_locale = I18n.default_locale.to_s
      langs = request.env['HTTP_ACCEPT_LANGUAGE'].to_s.split(',').map do |lang|
        l, q = lang.split(';q=')
        [l, (q || '1').to_f]
      end
      langs = langs.sort_by(&:last).map(&:first).reverse
      langs.each do |lang|
        if available_locales.include?(lang)
          locale = lang
          break
        end
        lang_fallback = lang.split('-')[0]
        if available_locales.include?(lang_fallback)
          locale = lang_fallback
          break
        end
      end
    end
    if available_locales.include?(locale)
      I18n.locale = locale
      return unless vs_locale_in_path
      head(:found, location: localized_path(path_locale, locale)) if I18n.locale != I18n.default_locale && locale.to_s != params.delete(:locale) && !request.xhr?
    elsif default_locale || !vs_locale_in_path
      I18n.locale = default_locale || I18n.default_locale
    else
      head(:found, location: localized_path(path_locale, nil))
    end
  end

  private

  # This page's URL in another language (nil: without one), for a relative
  # redirect: its path with the locale segment swapped, and its query string
  # carried along as it is, never parsed (an SSO callback's code and state).
  # Leading slashes and backslashes collapse to one: always a path of this
  # site, never //host.
  def localized_path(from, to)
    path = "/#{request.path.sub(%r{\A[/\\]+}, '')}"
    path = path.sub(%r{\A/#{Regexp.escape(from)}(?=/|\z)}, '') if from.present?
    path = "/#{path.sub(%r{\A[/\\]+}, '')}"
    path = to.present? ? "/#{to}#{path == '/' ? '' : path}" : path
    request.query_string.present? ? "#{path}?#{request.query_string}" : path
  end
end
