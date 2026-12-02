# Security notices to users (login, password reset, password change) and
# group join requests.
class VueScaffold::SecurityMailer < VueScaffold.config.parent_mailer.constantize
  # To a manager or admin of the group: someone asks to join. The link opens
  # the site; the request is decided there, signed in (Pending group requests).
  def group_join_request(membership, email, locale)
    @locale = locale
    @requester = membership.user
    @group = membership.group
    @link = site_link(locale)
    mail(from: VueScaffold::Configuration['site_email'], to: email,
         subject: I18n.t('security.mailers.join_request_subject', group: @group.name, locale: locale))
  end

  # To the requester: their request was approved or rejected.
  def group_join_decision(membership, locale)
    @locale = locale
    @group = membership.group
    @approved = membership.status == VueScaffold::Membership::NORMAL
    @link = site_link(locale)
    key = @approved ? 'join_approved_subject' : 'join_rejected_subject'
    mail(from: VueScaffold::Configuration['site_email'], to: membership.user.email,
         subject: I18n.t("security.mailers.#{key}", group: @group.name, locale: locale))
  end

  def login_notice(time, email, login, referer, ip, agent, locale)
    @locale = locale
    @login = login
    @agent = agent
    @time = time
    @referer = referer
    @ip = ip
    geoip = VueScaffold.ip_location(ip)
    @ip += " - #{geoip}" if geoip
    mail(from: VueScaffold::Configuration['site_email'], to: email, subject: I18n.t('security.mailers.notice_login_subject', login: login, locale: locale))
  end

  def password_reset_notice(time, email, login, token, referer, ip, agent, locale)
    @locale = locale
    @login = login
    @token = token
    @agent = agent
    @time = time
    @referer = referer
    @ip = ip
    geoip = VueScaffold.ip_location(ip)
    @ip += " - #{geoip}" if geoip
    mail(from: VueScaffold::Configuration['site_email'], to: email, subject: I18n.t('security.mailers.notice_password_reset_subject', login: login, locale: locale))
  end

  def password_update_notice(time, email, login, referer, ip, agent, locale)
    @locale = locale
    @login = login
    @agent = agent
    @time = time
    @referer = referer
    @ip = ip
    geoip = VueScaffold.ip_location(ip)
    @ip += " - #{geoip}" if geoip
    mail(from: VueScaffold::Configuration['site_email'], to: email, subject: I18n.t('security.mailers.notice_password_update_subject', login: login, locale: locale))
  end

  private

  # The site's start page (site_host), in the given locale.
  def site_link(locale)
    protocol = ActionMailer::Base.default_url_options[:protocol] || (Rails.env.production? ? 'https' : 'http')
    "#{protocol}://#{VueScaffold::Configuration['site_host']}/#{locale}"
  end
end
