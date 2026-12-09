class VueScaffold::SessionsController < VueScaffold::ApplicationController
  scaffold_model 'VueScaffold::Session'
  # pages a browser opens: the single sign-on steps (redirects to and from
  # the provider) and the site root (the page shell, the status report);
  # they are the sign-in itself and check what they show. The rest (sign-in,
  # logout, password reset) are JSON requests, prepared and authorized as any
  # scaffold controller's (VueScaffold::Controller).
  skip_before_action :vs_init, only: %i[sso authorize root]







  # Single sign-on, step 1 (in the login dialog's popup): start an attempt
  # and go to the provider (VueScaffold::SSO).
  def sso
    key = VueScaffold::SSO.key_for(params[:provider]) # (one of config.sso's: the first without provider=)
    return head(:not_found) unless VueScaffold::SSO.key?(key)
    attempt = VueScaffold::SSO.begin!(session, request, prompt: params[:prompt], provider: key)
    redirect_to VueScaffold::SSO.provider(key).authorize_url(request, attempt), allow_other_host: true
  rescue VueScaffold::SSO::Error, SocketError, SystemCallError, Timeout::Error, JSON::ParserError => e
    VueScaffold.debug("single sign-on could not start: #{e.class}: #{e.message}")
    @result = 'failed'
    render :authorize, layout: false
  end

  # Single sign-on, step 2: the provider sends the browser back here. The
  # popup tells the login dialog how it went (ok, disabled, unknown,
  # noconsent, failed) and closes.
  # Started from the sign-in pages (LoginsController#sso): back to the page
  # instead, or to the sign-in page saying why not.
  def authorize
    respond_to do |format|
      format.html do
        page = session.delete(:vs_sso_page) # (read before a sign-in starts a new session)
        failure_to = session.delete(:vs_sso_failure_to)
        @result = sso_sign_in
        return render(layout: false) unless page
        if @result == 'ok'
          redirect_to VueScaffold::Authenticator.new(self).after_sign_in_path, status: :see_other
        elsif %w[confirmed not_yours stale].include?(@result) # confirming it's them: on (to the connect, or the page)
          flash[:alert] = I18n.t("security.texts.sso_#{@result}") unless @result == 'confirmed'
          redirect_to VueScaffold::Authenticator.new(self).after_sign_in_path, status: :see_other
        elsif %w[linked taken exists].include?(@result) # connecting the signed-in user's account: back to the site
          flash[@result == 'linked' ? :notice : :alert] = I18n.t("security.texts.sso_#{@result}")
          redirect_to VueScaffold::Authenticator.new(self).after_sign_in_path, status: :see_other
        elsif %w[otp_required otp_setup].include?(@result) # the user's one-time password (or one to set up): the sign-in pages' code step
          redirect_to Rails.application.routes.url_helpers.vue_scaffold_login_code_path(locale: I18n.locale), status: :see_other
        elsif failure_to # (started from an app's own sign-in page: back there, saying why)
          redirect_to "#{failure_to}#{failure_to.include?('?') ? '&' : '?'}sso_error=#{CGI.escape(@result.to_s)}", status: :see_other
        else
          flash[:alert] = I18n.t("security.texts.#{@result == 'disabled' ? 'login_disabled' : "sso_#{@result}"}")
          redirect_to Rails.application.routes.url_helpers.vue_scaffold_login_path(locale: I18n.locale), status: :see_other
        end
      end
      format.all { head :no_content }
    end
  end

  def root
    respond_to do |format|
      format.html do
        if params.key?('stat')
          return (head :no_content) unless VueScaffold.principal(current_user).try(:site_permission?, 'dashboard')
          render html: VueScaffold.config.status_report&.call(self, :html).to_s.html_safe
        else
          render html: '', layout: VueScaffold.config.layout
        end
      end
      format.all { head :no_content }
    end
  end

  # The login dialog's single sign-on, second step: the user's one-time
  # password, when the provider asked for no second factor itself (the
  # popup reported otp_required). 200 signed in; 424 a wrong code, 423
  # locked, 408 nothing waiting (expired, or no single sign-on).
  def sso_code
    respond_to do |format|
      format.json do
        authenticator = VueScaffold::Authenticator.new(self)
        user = authenticator.pending_sign_in(sso: true)
        return head(:request_timeout) unless user
        outcome = authenticator.one_time_password(user, params[:otp], sso: true)
        return render(json: { login: user.login, otp_secret: outcome.data[:otp_secret] }, status: 428) if outcome.status == :otp_setup
        return head(VueScaffold::Authenticator::STATUS_CODES[outcome.status]) unless outcome.status == :ok
        render json: { login: user.login, name: user.name }, status: :ok
      end
      format.all { head :no_content }
    end
  end

  # "Confirm it's you" (POST /sessions/confirm), before connecting a
  # single sign-on account or setting a first password; the session stays
  # as it is. Without a password: confirmed (signed in or confirmed in the
  # last 10 minutes) or the dialog to ask with (the password, or the
  # accounts connected before: each confirms through the provider, then
  # goes to target). With one: 200 confirmed, 403 wrong (counted towards the
  # lockout), 423 locked. 403 too when nobody (or a simulation, or a kiosk
  # user) is signed in.
  def confirm
    respond_to do |format|
      format.json do
        user = current_user
        return head(:forbidden) unless user && !user.immutable && !session[:simulated_user_id]
        authenticator = VueScaffold::Authenticator.new(self)
        unless params.key?(:password)
          return render(json: { confirmed: true }) if authenticator.recently_verified?
          return render(json: { confirmed: false, dialog: confirm_dialog(user, params[:target]) })
        end
        case authenticator.confirm_password(user, params[:password])
        when :ok then render json: { confirmed: true }
        when :locked then render json: { error: I18n.t('security.texts.confirm_locked') }, status: :locked
        else render json: { error: I18n.t('security.texts.confirm_wrong') }, status: :forbidden
        end
      end
      format.all { head :no_content }
    end
  end

  # The login dialog's sign-in (VueScaffold::Authenticator): 200 with the user
  # (or, for a forced password change, the reset token to set a new one);
  # 403 unknown or wrong, 423 locked, 406 disabled, 412 a one-time password
  # needed, 424 a wrong one.
  def create
    respond_to do |format|
      format.json do
        outcome = VueScaffold::Authenticator.new(self).password(params[:login], params[:password], otp: params[:otp])
        return render(json: { login: outcome.user.login, otp_secret: outcome.data[:otp_secret] }, status: 428) if outcome.status == :otp_setup
        return head(VueScaffold::Authenticator::STATUS_CODES[outcome.status]) unless %i[ok password_change].include?(outcome.status)
        user = outcome.user
        render json: {
          login: user.login,
          name: user.name,
          force_password_change: user.force_password_change,
          password_minimum_length: VueScaffold::Security.password_minimum_length,
          password_rules: VueScaffold::Security.password_rules,
          reset_password_token: outcome.data[:reset_password_token],
          email: outcome.data[:email],
          otp_secret: outcome.data[:otp_secret]
        }.compact, status: :ok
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
          VueScaffold::Authenticator.new(self).sign_out! # a new session; this one's sockets dropped
          @current_user = nil
          @status = I18n.t('scaffold.actions.logout')
          render json: @json.merge({ '_logout_': true, url: Rails.application.routes.url_helpers.sessions_path(locale: I18n.locale), sso: VueScaffold::Security.sso_providers(request) }), status: :ok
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
  # be asked for after lockout_expiry. Turned off, only a required password
  # change (the token from signing in) is taken.
  def reset_password
    respond_to do |format|
      format.json do
        enabled = VueScaffold::Security.reset_password_enabled?
        disabled = -> { render(json: { message: I18n.t('security.texts.reset_password_disabled') }, status: :forbidden) }
        return disabled.call unless enabled || params.key?(:reset_password_token)
        authenticator = VueScaffold::Authenticator.new(self)
        return (head :too_many_requests) if authenticator.reset_throttled? # too many wrong logins and emails from here
        user = authenticator.reset_lookup(params[:login], params[:email])
        # turned off (session_reset_password_enabled): no code is sent, and none
        # taken, but the one a sign-in gave a user who must change their password
        # (never emailed); an unknown user is told the same (nothing learned)
        return disabled.call unless enabled || user&.force_password_change
        return (head :not_acceptable) if user.nil?
        outcome = if params.key?(:reset_password_token)
          authenticator.reset_password(user, token: params[:reset_password_token], password: params[:password], otp: params[:otp], enable_otp: params[:enable_otp])
        else
          authenticator.send_reset_token(user)
        end
        case outcome.status
        when :ok then render json: { login: user.login, name: user.name }, status: :ok
        when :sent, :needs_password then render json: outcome.data, status: :ok
        when :weak_password then render json: { error: outcome.data[:message] }, status: :unprocessable_content
        when :otp_setup then render json: { otp_secret: outcome.data[:otp_secret], otp_mandatory: true }, status: 428
        else head VueScaffold::Authenticator::STATUS_CODES[outcome.status]
        end
      end
      format.all { head :no_content }
    end
  end

  private

  # What the Confirm it's you step shows: the password, when the user has
  # one, and the providers of the accounts they connected (still
  # configured), each a page to confirm through and then go to target
  def confirm_dialog(user, target)
    target = VueScaffold::Authenticator.local_path(target)
    urls = Rails.application.routes.url_helpers
    keys = user.identities.select(&:usable?).map { |identity| VueScaffold::SSO.key?(identity.provider) ? identity.provider.to_s : VueScaffold::SSO.providers.keys.find { |key| VueScaffold::SSO.declared_issuer(key) == identity.issuer.to_s.chomp('/') } }.compact.uniq
    password = user.password_digest.present?
    keys = [] if password # (a user with a password confirms with it: the stronger check)
    step = VueScaffold::Authenticator.step_token(session)
    providers = keys.map do |key|
      query = { confirm: 1, step: step, return_to: target }.compact
      query[:provider] = key unless key == VueScaffold::SSO::DEFAULT_KEY
      { label: I18n.t('security.texts.confirm_with', provider: VueScaffold::SSO.label(key)), icon: VueScaffold::SSO.icon(key), href: urls.vue_scaffold_login_sso_path(locale: I18n.locale, **query) }.compact
    end
    { label: I18n.t('security.texts.confirm_title'), text: I18n.t(password ? 'security.texts.confirm_password_text' : 'security.texts.confirm_sso_text'),
      password: password, password_label: VueScaffold::User.human_attribute_name(:password),
      confirm_label: I18n.t('security.texts.confirm_button'), cancel_label: I18n.t('scaffold.buttons.cancel'), providers: providers }
  end

  # (the popup reports how it went: ok, disabled, unknown, noconsent, failed)
  def sso_sign_in = VueScaffold::Authenticator.new(self).single_sign_on(params)
end
