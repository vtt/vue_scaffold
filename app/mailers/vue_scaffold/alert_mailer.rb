# The app's own alerts (VueScaffold::Alerts, docs/design/app-alerts.md):
# what's on, still on, or cleared, for one recipient. From noreply@ the
# site_host named after the site, as the security notices; in the site's
# default language. (Replication's alerts have their own: ReplicationMailer.)
class VueScaffold::AlertMailer < VueScaffold.config.parent_mailer.constantize
  # items: [{ 'what' => opened|repeated|cleared, 'level', 'node', 'message',
  # 'since', 'cleared', 'url', 'record_url' }] (VueScaffold::Alerts.item);
  # node: the node that sent it (nil without replication)
  def alert_notice(email, items, node = nil)
    I18n.with_locale(I18n.default_locale) do
      @items = items
      @node = node
      on = items.count { |item| item['what'] != 'cleared' }
      cleared = items.size - on
      parts = []
      parts << I18n.t('alerts.mailers.alerts_on', count: on) if on.positive?
      parts << I18n.t('alerts.mailers.alerts_cleared', count: cleared) if cleared.positive?
      mail(from: sender, to: email, subject: "[#{VueScaffold.site_title}] #{parts.join(', ')}")
    end
  end

  # "2026-12-26 12:00 UTC"
  def self.time(iso) = iso.present? ? Time.parse(iso).utc.strftime('%F %H:%M UTC') : ''

  private

  def sender = email_address_with_name(VueScaffold.noreply_email, VueScaffold.site_title)
end
