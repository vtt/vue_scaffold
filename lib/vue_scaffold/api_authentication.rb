# Signing in API requests with a user's API token (Users screen: Reset API
# token). Include it in the app's API controllers:
#
#   class Api::V1::BaseController < ActionController::API
#     include VueScaffold::ApiAuthentication
#
#     def index
#       render json: Project.authorized_query(current_api_user)
#     end
#   end
#
# Each request sends the login and its token in headers: Token-Login and
# Token-Key, and optionally Token-Operator (who uses the token, written to
# the audit trail beside the login). A request signed in this way has
# current_api_user, and the audit trail names it, the operator and the API
# path. Wrong tokens count against the login and, after
# session_lockout_attempts of them, lock it for API use (not for signing in
# on the site) for session_lockout_expiry; audited as failed_api and
# locked_api. Refused requests (no such enabled user, a wrong token, a lock)
# answer 403 alike.
module VueScaffold::ApiAuthentication
  extend ActiveSupport::Concern

  MINIMUM_TOKEN_LENGTH = 30 # issued tokens have 50 characters; shorter ones are not taken

  included do
    include Token
    prepend_around_action :vs_authenticate_api_token
    # a write the token's user may not make: 403 (VueScaffold::WriteGuard)
    rescue_from(VueScaffold::WriteRefused) { head :forbidden }
    skip_origin_check if respond_to?(:skip_origin_check) # other programs call an API
  end

  # The token check alone, for a controller that takes either a session or a
  # token (VueScaffold::AttachmentsController: a token when the request
  # sends Token-Login).
  module Token
    def current_api_user = @current_api_user

    private

    def vs_authenticate_api_token(&action)
      user = VueScaffold::User.find_by(login: request.headers['Token-Login'].to_s.downcase, enabled: true)
      return head(:forbidden) unless user
      vs_audit_context(ip_address: request.remote_ip.to_s, user_id: user.id, user_login: user.login, api: request.path) do
        token = user.tokens['api'].to_s
        if Time.now.to_i - user.timestamps['api_locked'].to_i < VueScaffold::Security.lockout_expiry.to_i
          head :forbidden
        elsif token.length >= MINIMUM_TOKEN_LENGTH && ActiveSupport::SecurityUtils.secure_compare(token, request.headers['Token-Key'].to_s)
          if user.counters['api_attempts'].to_i > 0
            user.counters['api_attempts'] = 0
            VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
          end
          @current_api_user = user
          operator = request.headers['Token-Operator'].present? ? "#{user.login} (#{request.headers['Token-Operator']})" : user.login
          vs_as_api_user(user) do
            VueScaffold::Audit.set(ip_address: request.remote_ip.to_s, user_id: user.id, user_login: operator, api: request.path)
            action.call
          end
        else
          vs_count_api_failure(user)
          head :forbidden
        end
      end
    end

    # The request runs as the token's user: what it writes is authorized for
    # that user (VueScaffold::WriteGuard), in a controller with the platform's
    # request context or without one (ActionController::API).
    def vs_as_api_user(user)
      @vs_api_user = user # (RequestContext: the request's user, not the session's)
      if VueScaffold::RequestContext.active?
        before = Thread.current[:current_user]
        begin
          Thread.current[:current_user] = user
          yield
        ensure
          Thread.current[:current_user] = before
        end
      else
        VueScaffold::RequestContext.with_request_data(ip: request.remote_ip.to_s, session: {}, user: user) { yield }
      end
    end

    # who the audit trail names for the request; put back after it, also when
    # it fails (API controllers may not reset it per request)
    def vs_audit_context(values)
      before = VueScaffold::Audit.data.dup
      VueScaffold::Audit.set(values)
      yield
    ensure
      VueScaffold::Audit.data.replace(before) if before
    end

    # a wrong token: counted, and the login locked for API use at the limit
    def vs_count_api_failure(user)
      user.counters['api_attempts'] = user.counters['api_attempts'].to_i + 1
      user.counters['api_failures'] = user.counters['api_failures'].to_i + 1
      locked = user.counters['api_attempts'] >= VueScaffold::Security.lockout_attempts
      user.timestamps['api_locked'] = Time.now.to_i if locked
      VueScaffold.trusted_write { VueScaffold::Audit.disable { user.save(validate: false) } }
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: locked ? 'locked_api' : 'failed_api')
    end
  end
end
