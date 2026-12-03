# Security notices to users (login, password reset, password change), from
# site_email named after the site (site_title).
class VueScaffold::SecurityMailer < VueScaffold.config.parent_mailer.constantize
  def login_notice(time, email, login, referer, ip, agent, locale)
    @locale = locale
    @login = login
    @agent = agent
    @time = time
    @referer = referer
    @ip = ip
    geoip = VueScaffold.ip_location(ip)
    @ip += " - #{geoip}" if geoip
    mail(from: sender, to: email, subject: titled(I18n.t('security.mailers.notice_login_subject', login: login, locale: locale)))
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
    mail(from: sender, to: email, subject: titled(I18n.t('security.mailers.notice_password_reset_subject', login: login, locale: locale)))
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
    mail(from: sender, to: email, subject: titled(I18n.t('security.mailers.notice_password_update_subject', login: login, locale: locale)))
  end

  private

  # site_email, named after the site (site_title): "Masterhub <webmaster@...>"
  def sender = email_address_with_name(VueScaffold::Configuration['site_email'], VueScaffold.site_title)

  # a subject that says which site it is from: "[Masterhub] ..."
  def titled(subject) = "[#{VueScaffold.site_title}] #{subject}"
end
