# The sign-in pages (plain HTML, no Vue) for the app's own pages, which
# VueScaffold::Authentication sends here and back:
#
#   GET/POST  /login            login and password
#   GET/POST  /login/code       the one-time password, for a user who has one
#   GET/POST  /login/password   a new password: one an admin forced, or a
#                               reset (the emailed token first)
#   GET/POST  /login/reset      asks for a reset token (login and email)
#   GET       /login/sso        single sign-on (back at /sessions/authorize)
#   POST|DELETE /logout         signs out (?return_to= a path of this site)
#
# The rules are VueScaffold::Authenticator's, the login dialog's own. Only a
# path of this site is ever gone back to. Between steps the session keeps
# who is signing in, never a password.
class VueScaffold::LoginsController < VueScaffold.config.parent_controller.constantize
  include VueScaffold::Authentication
  include VueScaffold::OriginCheck # (whether or not the app's base controller has it: these forms sign in)
  allow_unauthenticated_access

  layout -> { VueScaffold.config.login_layout }
  helper_method :vs_otp_qr_svg, :vs_reset_enabled?, :vs_sso_enabled?

  STEP_TTL = 10.minutes # a password checked, waiting for its code; a reset under way

  def new
    remember_return_to
    redirect_to after_sign_in_path, status: :see_other if signed_in?
  end

  def create
    @login = params[:login].to_s
    outcome = authenticator.password(params[:login], params[:password])
    proceed(outcome, :new)
  end

  def code
    user = pending_user or return redirect_to(login_page, status: :see_other)
    @otp_user = user
    @otp_secret = authenticator.otp_setup_secret(user) # (one required, none yet: set up here)
  end

  def verify_code
    user = pending_user or return redirect_to(login_page, status: :see_other)
    sso = authenticator.pending_sign_in(sso: true).present? # (after a single sign-on: its code)
    proceed(authenticator.one_time_password(user, params[:otp], sso: sso), :code)
  end

  # A new password: the token checked (an admin's forced change brings it;
  # a reset has it typed in), then the new password and, for a user with a
  # one-time password, a code (else one may be turned on)
  def password
    @change = password_change or return
    return unless @change['token']
    outcome = authenticator.reset_password(@user, token: @change['token'], password: '')
    return expired_change(outcome) unless outcome.status == :needs_password
    @password_minimum_length = outcome.data[:password_minimum_length]
    @password_rules = outcome.data[:password_rules]
    @otp_mandatory = outcome.data[:otp_mandatory]
    @otp_required = outcome.data[:otp_required]
    @otp_secret = outcome.data[:otp_secret]
  end

  def update_password
    @change = password_change or return
    unless @change['token'] # a reset: the emailed token first
      outcome = authenticator.reset_password(@user, token: params[:reset_password_token].to_s.strip, password: '')
      return refuse(outcome.status, :password) unless outcome.status == :needs_password
      authenticator.renew! # the checked token goes in it: never in a session someone else may hold the id of
      session[:vs_password_change] = @change.merge('token' => params[:reset_password_token].to_s.strip)
      return redirect_to(vs_path(:vue_scaffold_login_password_path), status: :see_other)
    end
    if params[:password].to_s != params[:password_confirmation].to_s
      flash[:alert] = I18n.t('security.texts.password_matching')
      return redirect_to(vs_path(:vue_scaffold_login_password_path), status: :see_other)
    end
    outcome = authenticator.reset_password(@user, token: @change['token'], password: params[:password], otp: params[:otp].presence,
                                                  enable_otp: params[:enable_otp] == '1')
    case outcome.status
    when :ok then redirect_to after_sign_in_path, status: :see_other
    when :needs_password, :weak_password
      flash[:alert] = outcome.data[:message] || VueScaffold::Security.password_error('')
      redirect_to vs_path(:vue_scaffold_login_password_path), status: :see_other
    when :invalid_token, :expired then expired_change(outcome)
    when :otp_setup
      flash[:alert] = I18n.t('security.texts.otp_mandatory_help')
      redirect_to vs_path(:vue_scaffold_login_password_path), status: :see_other
    else
      flash[:alert] = message(outcome.status)
      redirect_to vs_path(:vue_scaffold_login_password_path), status: :see_other
    end
  end

  def reset
    remember_return_to
  end

  def send_reset
    return render(:reset, status: :forbidden) unless vs_reset_enabled?
    @login = params[:login].to_s
    @email = params[:email].to_s
    if authenticator.reset_throttled? # too many wrong logins and emails from here
      flash.now[:alert] = I18n.t('security.texts.reset_password_throttled')
      return render(:reset, status: :too_many_requests)
    end
    user = authenticator.reset_lookup(params[:login], params[:email])
    unless user
      flash.now[:alert] = I18n.t('security.texts.reset_password_failed')
      return render(:reset, status: :unprocessable_content)
    end
    authenticator.send_reset_token(user)
    session[:vs_password_change] = { 'login' => user.login, 'email' => user.email, 'at' => Time.now.to_i }
    flash[:notice] = I18n.t('security.texts.reset_password_help')
    redirect_to vs_path(:vue_scaffold_login_password_path), status: :see_other
  end

  def sso
    key = VueScaffold::SSO.key_for(params[:provider])
    return head(:not_found) unless VueScaffold::SSO.key?(key)
    remember_return_to
    # a sign-in started from an app's own page (?failure_to=, a path of this
    # site): back there with ?sso_error=<why> when it doesn't sign in
    # (set each time, none when it doesn't apply: never one left by an earlier attempt)
    session[:vs_sso_failure_to] = (VueScaffold::Authenticator.local_path(params[:failure_to]) if params[:link].blank? && params[:confirm].blank?)
    # an app's frontend (?frontend=, its controller_path: vs_sso): its own
    # behaviour for this sign-in; one that isn't, or a provider it doesn't
    # show: refused
    frontend = params[:frontend].to_s.presence
    if frontend
      options = VueScaffold::SSO.frontend(frontend)
      unless options && VueScaffold::SSO.frontend_provider_keys(options).include?(key)
        back = session.delete(:vs_sso_failure_to)
        return redirect_to("#{back}#{back.include?('?') ? '&' : '?'}sso_error=failed", status: :see_other) if back
        flash[:alert] = I18n.t('security.texts.sso_failed')
        return redirect_to(login_page, status: :see_other)
      end
    end
    link = confirm = nil
    if params[:link].present? || params[:confirm].present?
      # connecting the signed-in user's account (from the profile), or
      # confirming it's them with one connected before: never while
      # simulating, nor for a shared kiosk user
      user = current_user
      return redirect_to(login_page, status: :see_other) unless user && !user.immutable && !session[:simulated_user_id]
      # (only from the site's own pages: their links carry the session's token)
      return redirect_to(after_sign_in_path, status: :see_other) unless VueScaffold::Authenticator.step_token?(session, params[:step])
      if params[:confirm].present?
        confirm = user.id # (with a password too: one not remembered, confirmed through the provider instead)
      elsif authenticator.recently_verified? # (someone at an unlocked screen can't add their own account)
        link = user.id
      else # not confirmed in the last 10 minutes (the profile's Confirm it's you comes first): back, signed in still
        flash[:alert] = I18n.t('security.texts.sso_reauthenticate')
        return redirect_to(after_sign_in_path, status: :see_other)
      end
    end
    attempt = VueScaffold::SSO.begin!(session, request, prompt: params[:prompt], provider: key, link: link, confirm: confirm, frontend: (frontend unless link || confirm))
    session[:vs_sso_page] = true # back at /sessions/authorize: to the page, not the dialog's popup
    redirect_to VueScaffold::SSO.provider(key).authorize_url(request, attempt), allow_other_host: true
  rescue VueScaffold::SSO::Error, SocketError, SystemCallError, Timeout::Error, JSON::ParserError => e
    VueScaffold.debug("single sign-on could not start: #{e.class}: #{e.message}")
    flash[:alert] = I18n.t('security.texts.sso_failed')
    redirect_to login_page, status: :see_other
  end

  # "Stay signed in on this device?", once, after a sign-in. As JSON (the
  # login dialog, after its own sign-in): whether to ask it, and the days
  # an unused device lasts ({ offer:, days: }), by the same rule as the pages
  def remember
    return render(json: { offer: signed_in? && authenticator.offer_trust?, days: VueScaffold::TrustedDevice.days }) if request.format.json?
    return redirect_to(login_page, status: :see_other) unless signed_in?
    @return_to = session[:vs_trust_return] || '/'
  end

  # The answer (remember=1: yes); JSON: 204, the dialog going on itself
  def trust
    json = request.format.json?
    return (json ? head(:unauthorized) : redirect_to(login_page, status: :see_other)) unless signed_in?
    session[:vs_trust_asked] = true
    VueScaffold::TrustedDevice.remember!(current_user, self) if params[:remember].to_s == '1' && authenticator.may_trust?
    return head(:no_content) if json
    redirect_to VueScaffold::Authenticator.local_path(session.delete(:vs_trust_return)) || '/', status: :see_other
  end

  # This browser forgets its remembered device (the session goes on); 204
  def forget
    VueScaffold::TrustedDevice.forget!(self)
    head :no_content
  end

  # The login dialog, its session over: a remembered device signed this
  # request in again (VueScaffold::Authentication), or 401
  def resume
    signed_in? ? head(:no_content) : head(:unauthorized)
  end

  def destroy
    back = VueScaffold::Authenticator.local_path(params[:return_to])
    authenticator.sign_out!
    flash[:notice] = I18n.t('security.pages.signed_out')
    redirect_to back || login_page, status: :see_other
  end

  private

  def authenticator = (@authenticator ||= VueScaffold::Authenticator.new(self))
  def vs_path(helper, **options) = Rails.application.routes.url_helpers.public_send(helper, locale: I18n.locale, **options)
  def login_page = vs_path(:vue_scaffold_login_path)
  def vs_reset_enabled? = VueScaffold::Security.reset_password_enabled?
  def vs_sso_enabled? = VueScaffold::SSO.enabled?

  # where to go back to (?return_to=, a path of this site; never a sign-in page)
  def remember_return_to
    path = VueScaffold::Authenticator.local_path(params[:return_to])
    session[:vs_return_to] = path if path && (!path.start_with?(login_page) || VueScaffold::Authenticator.sso_step_path?(path)) # (connecting an account, once confirmed)
  end

  def after_sign_in_path = authenticator.after_sign_in_path

  # What an outcome leads to: the page it went back to, the next step, or
  # this page again saying why not
  def proceed(outcome, page)
    case outcome.status
    when :ok
      session.delete(:vs_pending_login)
      redirect_to after_sign_in_path, status: :see_other
    when :otp_required, :otp_setup
      return refuse(outcome.status, page) if page == :code # (no code typed: asked again)
      authenticator.renew! # a password checked: a new session id before it remembers that
      session[:vs_pending_login] = { 'user_id' => outcome.user.id, 'at' => Time.now.to_i }
      redirect_to vs_path(:vue_scaffold_login_code_path), status: :see_other
    when :password_change
      session.delete(:vs_pending_login)
      authenticator.renew! # the reset token goes in it: never in a session someone else may hold the id of
      session[:vs_password_change] = { 'login' => outcome.user.login, 'email' => outcome.user.email,
                                       'token' => outcome.data[:reset_password_token], 'at' => Time.now.to_i }
      redirect_to vs_path(:vue_scaffold_login_password_path), status: :see_other
    else
      refuse(outcome.status, page)
    end
  end

  def refuse(status, page)
    flash.now[:alert] = message(status)
    if page == :password
      @change = password_change(redirect: false)
    elsif page == :code && (@otp_user = pending_user)
      @otp_secret = authenticator.otp_setup_secret(@otp_user)
    end
    render page, status: :unprocessable_content
  end

  def message(status)
    key = { unknown: 'login_failed', invalid: 'login_failed', locked: 'login_locked', disabled: 'login_disabled',
            otp_invalid: 'login_failed_otp', otp_required: 'login_failed_otp', invalid_token: 'reset_password_token_failed',
            expired: 'reset_password_token_expired', same_password: 'password_old', no_user: 'reset_password_failed' }[status] || 'login_failed'
    I18n.t("security.texts.#{key}")
  end

  # the user whose password (or single sign-on) checked out, waiting for the code
  def pending_user = authenticator.pending_sign_in(sso: false) || authenticator.pending_sign_in(sso: true)

  # the password change under way (forced, or a reset), and its user
  def password_change(redirect: true)
    change = session[:vs_password_change]
    limit = [ STEP_TTL.to_i, VueScaffold::Security.reset_password_expiry.to_i ].max
    @user = authenticator.reset_user(change['login'], change['email']) if change.is_a?(Hash) && Time.now.to_i - change['at'].to_i <= limit
    return change if @user
    session.delete(:vs_password_change)
    redirect_to(login_page, status: :see_other) if redirect
    nil
  end

  def expired_change(outcome)
    session.delete(:vs_password_change)
    flash[:alert] = message(outcome.status == :invalid_token ? :invalid_token : :expired)
    redirect_to vs_path(:vue_scaffold_login_reset_path), status: :see_other
  end

  # The QR code an authenticator app scans (the dialog's own otpauth link),
  # as inline SVG: made here, the secret never leaves the page
  def vs_otp_qr_svg(login, secret) = VueScaffold::Authenticator.otp_qr_svg(request.host, login, secret).html_safe
end
