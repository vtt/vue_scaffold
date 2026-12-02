# Security notices to users (login, password reset, password change).
class VueScaffold::SecurityMailer < VueScaffold.config.parent_mailer.constantize
  def group_join_request(locale, email, *groups)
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
end
