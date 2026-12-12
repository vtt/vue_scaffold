# Replication conflicts told to the person whose work was undone (§9.7): their
# record went to the recycle bin (a unique value another record took first, or
# its parent deleted on another site while the sites were cut off). From
# site_email named after the site, as the security notices.
class VueScaffold::ReplicationMailer < VueScaffold.config.parent_mailer.constantize
  def conflict_notice(email, login, what, message, locale)
    @locale = locale
    @login = login
    @what = what
    @message = message
    mail(from: sender, to: email,
         subject: "[#{VueScaffold.site_title}] #{I18n.t('replication.mailers.conflict_subject', what: what, locale: locale, default: '%{what}: moved to the recycle bin')}")
  end

  private

  def sender = email_address_with_name(VueScaffold::Configuration['site_email'], VueScaffold.site_title)
end
