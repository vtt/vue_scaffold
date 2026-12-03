class VueScaffold::SessionsController < VueScaffold::ApplicationController
  scaffold_model 'VueScaffold::Session'







  # Single sign-on, step 1 (in the login dialog's popup): start an attempt
  # and go to the provider (VueScaffold::SSO).
  def sso
    return head(:not_found) unless VueScaffold::SSO.enabled?
    attempt = VueScaffold::SSO.begin!(session, request, prompt: params[:prompt])
    redirect_to VueScaffold::SSO.provider.authorize_url(request, attempt), allow_other_host: true
  rescue VueScaffold::SSO::Error, SocketError, SystemCallError, Timeout::Error, JSON::ParserError => e
    VueScaffold.debug("single sign-on could not start: #{e.class}: #{e.message}")
    @result = 'failed'
    render :authorize, layout: false
  end

  # Single sign-on, step 2: the provider sends the browser back here. The
  # popup tells the login dialog how it went (ok, disabled, unknown,
  # noconsent, failed) and closes.
  def authorize
    respond_to do |format|
      format.html do
        @result = sso_sign_in
        render layout: false
      end
      format.all { head :no_content }
    end
  end

  def root
    respond_to do |format|
      format.html do
        if params.key?('stat')
          return (head :no_content) unless current_user&.site_permission?('dashboard')
          render html: VueScaffold.config.status_report&.call(self, :html).to_s.html_safe
        else
          render html: '', layout: VueScaffold.config.layout
        end
      end
      format.all { head :no_content }
    end
  end

  def create
    respond_to do |format|
      format.json do
        user = VueScaffold::User.find_by(login: params[:login].to_s.downcase)
        return (head :forbidden) unless user
        return (head :locked) if Time.now.to_i - user.timestamps['locked'].to_i < VueScaffold::Security.lockout_expiry.to_i
        VueScaffold::Audit.set(ip_address: request.remote_ip.to_s, user_id: user.id, user_login: user.login)
        if user.password_digest && user.try(:authenticate, params[:password].to_s)
          return (head :not_acceptable) unless user.enabled # 406
          if user.tokens['otp'].to_s.length > 0
            return(head :precondition_failed) unless params[:otp] # 412
            return (head :failed_dependency) unless otp_sign_in(user, params[:otp]) # 424
          end
          unless user.immutable
            user.ips['login_history'] ||= []
            VueScaffold::SecurityMailer.login_notice(Time.now.utc.to_s, user.email, user.login, request.referer, request.remote_ip.to_s, request.env["HTTP_USER_AGENT"], I18n.locale.to_s).deliver_later unless user.tokens['otp'].to_s.length > 0 || user.ips['login_history'].include?(request.remote_ip.to_s)
            user.ips['login'] = request.remote_ip.to_s
            user.counters['login'] ||= 0
            user.counters['login'] += 1
            user.counters['otp_attempts'] = 0
            user.counters['password_attempts'] = 0
            user.counters['reset_attempts'] = 0
            user.ips['login_history'] << request.remote_ip.to_s unless user.ips['login_history'].include?(request.remote_ip.to_s)
            user.timestamps['login'] = Time.now.to_i
            user.timestamps['locked'] = 0
            user.tokens['reset'] = ''
            if user.force_password_change
              @reset_token = SecureRandom.base58(10)
              @email = user.email
              user.tokens['reset'] = @reset_token
              user.timestamps['reset'] = Time.now.to_i
              user.tokens['otp_pending'] = ROTP::Base32.random if user.tokens['otp'].blank?
            end
            VueScaffold::Audit.disable { user.save(validate: false) }
            VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'login_success')
          end
          unless @reset_token
            # reset_session
            session[:auth] = 'local'
            session[:user_id] = user.id
            session[:login] = user.login
            session[:name] = user.name
            session[:timestamp] = Time.now.to_i
          end
          render json: {
            login: user.login,
            name: user.name,
            force_password_change: user.force_password_change,
            password_minimum_length: VueScaffold::Security.password_minimum_length,
            reset_password_token: @reset_token,
            email: @email,
            otp_secret: (user.tokens['otp_pending'] if @reset_token)
          }.compact, status: :ok
        else
          unless user.immutable || user.password_digest.nil?
            user.counters['password_attempts'] ||= 0
            user.counters['password_attempts'] += 1
            user.counters['password_failures'] ||= 0
            user.counters['password_failures'] += 1
            user.timestamps['locked'] = Time.now.to_i if user.counters['password_attempts'].to_i >= VueScaffold::Security.lockout_attempts
            VueScaffold::Audit.disable { user.save(validate: false) }
            VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: user.counters['password_attempts'].to_i >= VueScaffold::Security.lockout_attempts ? 'locked_password' : 'failed_password')
          end
          head :forbidden
        end
      end
      format.all { head :forbidden }
    end
  end


  # Logout of the requesting session (DELETE /sessions/0): ends a simulation
  # if one is active, else logs out. Ending another session is a scaffold
  # delete of its row, over the socket.
  def destroy
    respond_to do |format|
      format.json do
        if params[:id].to_s != '0'
          head :not_found
        elsif session[:simulated_user_id]
          session.delete(:simulated_user_id)
          @json['_reload_'] = true
          render json: @json, status: :ok
        else
          # reset_session
          session[:user_id] = nil
          session[:login] = nil
          session[:name] = nil
          @current_user = nil
          VueScaffold::Cable.disconnect_sessions(session.id.try(:private_id) || session.id.to_s) # drop this session's sockets
          @status = I18n.t('scaffold.actions.logout')
          render json: @json.merge({ '_logout_': true, url: Rails.application.routes.url_helpers.sessions_path(locale: I18n.locale), sso: VueScaffold::Security.sso_url(request) }), status: :ok
        end
      end
      format.all { head :no_content }
    end
  end

  # Password reset (POST /sessions/reset_password, login and email):
  #   without reset_password_token: emails a token (valid reset_password_expiry)
  #   with the token alone: checks it; answers the one-time password setup
  #     (otp_required when the user has one, else otp_secret to offer one)
  #   with the token and a new password: sets it and signs the user in; a
  #     user with a one-time password must give a code (412 without, 424
  #     wrong); enable_otp with a code from otp_secret turns one on.
  # A token guessed wrong lockout_attempts times stops working; a new one can
  # be asked for after lockout_expiry.
  def reset_password
    respond_to do |format|
      format.json do
        # turned off (session_reset_password_enabled): neither a code is sent nor one taken
        return render(json: { message: I18n.t('security.texts.reset_password_disabled') }, status: :forbidden) unless VueScaffold::Security.reset_password_enabled?
        # an immutable user (changed by site admins only) resets nothing: answered as no such user
        user = VueScaffold::User.find_by(enabled: true, immutable: false, login: params[:login].to_s.downcase, email: params[:email].to_s.downcase)
        return (head :not_acceptable) if user.nil?
        VueScaffold::Audit.set(user_id: user.id, user_login: user.login, ip_address: request.remote_ip.to_s)
        params.key?(:reset_password_token) ? reset_password_with_token(user) : send_reset_password_token(user)
      end
      format.all { head :no_content }
    end
  end

  private

  def send_reset_password_token(user)
    locked = Time.now.to_i - user.timestamps['reset_locked'].to_i <= VueScaffold::Security.lockout_expiry.to_i
    current = user.tokens['reset'].present? && Time.now.to_i - user.timestamps['reset'].to_i <= VueScaffold::Security.reset_password_expiry.to_i
    unless locked || current
      user.tokens['reset'] = SecureRandom.base58(10)
      user.tokens.delete('otp_pending')
      user.timestamps['reset'] = Time.now.to_i
      user.counters['reset_attempts'] = 0
      VueScaffold::Audit.disable { user.save(validate: false) }
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'reset_password_attempt')
      VueScaffold::SecurityMailer.password_reset_notice(Time.now.utc.to_s, user.email, user.login, user.tokens['reset'], request.referer, request.remote_ip.to_s, request.env["HTTP_USER_AGENT"], I18n.locale.to_s).deliver_now
    end
    render json: { password_minimum_length: VueScaffold::Security.password_minimum_length }, status: :ok
  end

  def reset_password_with_token(user)
    return (head :not_acceptable) if user.tokens['reset'].blank? # none asked for, used, or stopped after guessing
    return (head :request_timeout) if Time.now.to_i - user.timestamps['reset'].to_i > VueScaffold::Security.reset_password_expiry.to_i
    unless ActiveSupport::SecurityUtils.secure_compare(user.tokens['reset'].to_s, params[:reset_password_token].to_s)
      user.counters['reset_attempts'] = user.counters['reset_attempts'].to_i + 1
      user.counters['reset_failures'] = user.counters['reset_failures'].to_i + 1
      locked = user.counters['reset_attempts'] >= VueScaffold::Security.lockout_attempts
      if locked
        user.tokens['reset'] = ''
        user.timestamps['reset_locked'] = Time.now.to_i
      end
      VueScaffold::Audit.disable { user.save(validate: false) }
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: locked ? 'reset_locked' : 'reset_failed')
      return (head :not_acceptable)
    end
    otp_on = user.tokens['otp'].present?
    password = params[:password].to_s
    if password.length < VueScaffold::Security.password_minimum_length
      # the token alone (or a password too short): what the dialog needs next
      return render json: { password_minimum_length: VueScaffold::Security.password_minimum_length, otp_required: otp_on,
                            otp_secret: (pending_otp_secret(user) unless otp_on) }.compact, status: :ok
    end
    return (head :conflict) if user.password_digest && user.try(:authenticate, password)
    if otp_on
      return (head :locked) if Time.now.to_i - user.timestamps['locked'].to_i < VueScaffold::Security.lockout_expiry.to_i
      return (head :precondition_failed) if params[:otp].blank?
      return (head :failed_dependency) unless otp_sign_in(user, params[:otp])
    elsif ActiveModel::Type::Boolean.new.cast(params[:enable_otp])
      # turning one-time passwords on: a code from the secret offered proves the app has it
      secret = user.tokens['otp_pending']
      return (head :failed_dependency) unless secret.present? && otp_valid?(user, secret, params[:otp])
      user.tokens['otp'] = secret
    end
    user.tokens.delete('otp_pending')
    user.counters['reset_attempts'] = 0
    user.force_password_change = false
    user.password = password
    user.timestamps['locked'] = 0
    user.tokens['reset'] = ''
    VueScaffold::Audit.disable { user.save(validate: false) }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'reset_password_success')
    VueScaffold::SecurityMailer.password_update_notice(Time.now.utc.to_s, user.email, user.login, request.referer, request.remote_ip.to_s, request.env["HTTP_USER_AGENT"], I18n.locale.to_s).deliver_later
    reset_session
    session[:auth] = 'local'
    session[:user_id] = user.id
    session[:login] = user.login
    session[:name] = user.name
    session[:timestamp] = Time.now.to_i
    render json: { login: user.login, name: user.name }, status: :ok
  end

  # The one-time password secret offered while a password is (re)set, made
  # here (never by the browser) and kept until it is turned on or a new
  # reset starts.
  def pending_otp_secret(user)
    return user.tokens['otp_pending'] if user.tokens['otp_pending'].present?
    user.tokens['otp_pending'] = ROTP::Base32.random
    VueScaffold::Audit.disable { user.save(validate: false) }
    user.tokens['otp_pending']
  end

  # A code from the user's own one-time password, counted like a sign-in:
  # wrong codes add up to the lockout.
  def otp_sign_in(user, code)
    return true if otp_valid?(user, user.tokens['otp'], code)
    user.counters['otp_failures'] = user.counters['otp_failures'].to_i + 1
    user.counters['otp_attempts'] = user.counters['otp_attempts'].to_i + 1
    locked = user.counters['otp_attempts'] >= VueScaffold::Security.lockout_attempts
    user.timestamps['locked'] = Time.now.to_i if locked
    VueScaffold::Audit.disable { user.save(validate: false) }
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: locked ? 'locked_one_time_password' : 'failed_one_time_password')
    false
  end

  # A current code (30 s either side) not used before: each code works once.
  def otp_valid?(user, secret, code)
    return false if secret.blank? || code.blank?
    at = ROTP::TOTP.new(secret.to_s, issuer: request.host).verify(code.to_s, drift_behind: 30, drift_ahead: 30, after: user.timestamps['otp_used'].presence&.to_i)
    return false unless at
    user.timestamps['otp_used'] = at
    VueScaffold::Audit.disable { user.save(validate: false) }
    true
  end

  def sso_sign_in
    attempt = VueScaffold::SSO.finish!(session, params[:state])
    return 'noconsent' if attempt && params[:error].present? # refused at the provider
    return 'failed' unless attempt && params[:code].present? # no attempt of ours, or another state
    claims = begin
      VueScaffold::SSO.provider.claims(params[:code].to_s, request, attempt)
    rescue VueScaffold::SSO::Error, SocketError, SystemCallError, Timeout::Error, JSON::ParserError => e
      VueScaffold.debug("single sign-on refused: #{e.class}: #{e.message}")
      nil
    end
    return 'failed' unless claims.is_a?(Hash)
    VueScaffold::Audit.set(ip_address: request.remote_ip.to_s, operator: nil)
    user = VueScaffold::SSO.user_for(claims, request)
    return 'unknown' unless user.is_a?(VueScaffold::User)
    return 'disabled' unless user.enabled
    session[:auth] = 'sso'
    session[:user_id] = user.id
    session[:login] = user.login
    session[:name] = user.name
    session[:timestamp] = Time.now.to_i
    user.ips['sso'] = request.remote_ip.to_s
    user.ips['sso_history'] ||= []
    user.ips['sso_history'] << request.remote_ip.to_s unless user.ips['sso_history'].include?(request.remote_ip.to_s)
    user.counters['sso'] = user.counters['sso'].to_i + 1
    VueScaffold::Audit.disable { user.save(validate: false) }
    VueScaffold::Audit.set(operator: nil, ip_address: request.remote_ip.to_s, user_id: user.id, user_login: user.login)
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'login_sso')
    'ok'
  end
end
