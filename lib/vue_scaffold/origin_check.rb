# Cross-site request forgery protection by the request's origin instead of a
# token: requests that change state (anything but GET/HEAD/OPTIONS) must come
# from a page of this site. Browsers send the Origin header with such
# requests (and Sec-Fetch-Site), and a page on another site cannot forge it.
#
#   class ApplicationController < ActionController::Base
#     include VueScaffold::OriginCheck
#   end
#
# Other trusted origins: VueScaffold.config.allowed_origins (e.g. a separate
# front-end host). Requests carrying neither header (non-browser clients) are
# refused. Like Rails' token check, it is off when
# config.action_controller.allow_forgery_protection is false (test env).
# The WebSocket is covered by ActionCable's own origin check.
module VueScaffold::OriginCheck
  extend ActiveSupport::Concern

  SAFE_METHODS = %w[GET HEAD OPTIONS].freeze

  included do
    # replaces Rails' token check (on by default in new apps), which the
    # client does not take part in
    skip_forgery_protection if respond_to?(:skip_forgery_protection)
    before_action :vs_verify_origin
  end

  class_methods do
    def skip_origin_check(**options) = skip_before_action(:vs_verify_origin, **options)
  end

  module_function

  def same_origin?(request)
    origin = request.headers['Origin'].presence
    return [ request.base_url, *VueScaffold.config.allowed_origins ].include?(origin) if origin && origin != 'null'
    request.headers['Sec-Fetch-Site'].in?(%w[same-origin none]) # no Origin: trust only the browser's own statement
  end

  private

  def vs_verify_origin
    return if !allow_forgery_protection || request.request_method.in?(SAFE_METHODS)
    return if VueScaffold::OriginCheck.same_origin?(request)
    VueScaffold.debug("refused #{request.request_method} #{request.path}: origin #{request.headers['Origin'].inspect}, fetch site #{request.headers['Sec-Fetch-Site'].inspect}")
    head :forbidden
  end
end
