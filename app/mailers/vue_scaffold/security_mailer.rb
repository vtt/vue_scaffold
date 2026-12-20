# Security notices to users (login, password reset, password change, a
# single sign-on account connected or removed), from noreply@ the site_host
# named after the site (site_title); replies to the site admin (site_email).
class VueScaffold::SecurityMailer < VueScaffold.config.parent_mailer.constantize
  # A user's single sign-on account connected (added) or removed: queued, to
  # their primary email, from what is known of the request now
  def self.sign_in_method_notice(user, method_label, added:)
    ip = VueScaffold::Audit.data[:ip_address].to_s
    sign_in_method_changed(Time.now.utc.to_s, user.email, user.login, method_label.to_s, added, ip, I18n.locale.to_s)
  end

  def sign_in_method_changed(time, email, login, method_label, added, ip, locale)
    @locale = locale
    @login = login
    @time = time
    @method = method_label
    @added = added
    @ip = ip.presence || '-'
    geoip = VueScaffold.ip_location(ip) if ip.present?
    @ip += " - #{geoip}" if geoip
    key = added ? 'notice_sign_in_method_added' : 'notice_sign_in_method_removed'
    mail(from: sender, reply_to: VueScaffold.site_admin_email, to: email, subject: titled(I18n.t("security.mailers.#{key}_subject", login: login, locale: locale)))
  end

  # A user's email changed: queued, to the address it had (a reset now goes
  # to the new one: the owner learns of a change they didn't make)
  def self.email_change_notice(user, old_email)
    ip = VueScaffold::Audit.data[:ip_address].to_s
    email_changed(Time.now.utc.to_s, old_email, user.email, user.login, ip, I18n.locale.to_s)
  end

  def email_changed(time, old_email, new_email, login, ip, locale)
    @locale = locale
    @login = login
    @time = time
    @new_email = new_email
    @ip = ip.presence || '-'
    geoip = VueScaffold.ip_location(ip) if ip.present?
    @ip += " - #{geoip}" if geoip
    mail(from: sender, reply_to: VueScaffold.site_admin_email, to: old_email, subject: titled(I18n.t('security.mailers.notice_email_changed_subject', login: login, locale: locale)))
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
    mail(from: sender, reply_to: VueScaffold.site_admin_email, to: email, subject: titled(I18n.t('security.mailers.notice_login_subject', login: login, locale: locale)))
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
    mail(from: sender, reply_to: VueScaffold.site_admin_email, to: email, subject: titled(I18n.t('security.mailers.notice_password_reset_subject', login: login, locale: locale)))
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
    mail(from: sender, reply_to: VueScaffold.site_admin_email, to: email, subject: titled(I18n.t('security.mailers.notice_password_update_subject', login: login, locale: locale)))
  end

  private

  # noreply@ the site_host, named after the site (site_title): "Postgrid
  # <noreply@...>"; a reply goes to the site admin (site_email), when set
  def sender = email_address_with_name(VueScaffold.noreply_email, VueScaffold.site_title)

  # a subject that says which site it is from: "[Masterhub] ..."
  def titled(subject) = "[#{VueScaffold.site_title}] #{subject}"
end
