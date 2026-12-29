# Replication conflicts told to the person whose work was undone (§9.7): their
# record went to the recycle bin (a unique value another record took first, or
# its parent deleted on another site while the sites were cut off). From
# noreply@ the site_host named after the site, as the security notices.
class VueScaffold::ReplicationMailer < VueScaffold.config.parent_mailer.constantize
  # (its templates: the Engine's views have them with the whole platform; the
  # app's own app/views/vue_scaffold/replication_mailer still come first)
  append_view_path File.expand_path('../../views', __dir__)
  def conflict_notice(email, login, what, message, locale)
    @locale = locale
    @login = login
    @what = what
    @message = message
    mail(from: sender, to: email,
         subject: "[#{VueScaffold.site_title}] #{I18n.t('replication.mailers.conflict_subject', what: what, locale: locale, default: '%{what}: moved to the recycle bin')}")
  end

  # Replication alerts (VueScaffold::Replication::Alerts): what started, is
  # still on, or cleared on node `node`. items: [[message, cleared]];
  # nodes: the active nodes' names (the setup checked: one node alone, or
  # several)
  def alert_notice(email, node, items, nodes = nil)
    @node = node
    @items = items
    @setup = self.class.setup(node, nodes)
    on = items.count { |_, cleared| !cleared }
    subject = on.positive? ? "Replication check on #{node}: #{on} alert(s)" : "Replication check on #{node}: cleared"
    mail(from: sender, to: email, subject: "[#{VueScaffold.site_title}] #{subject}")
  end

  # "a single node (hel1): ..." or "3 nodes (a, b, c), this one a"
  def self.setup(node, nodes)
    nodes = Array(nodes)
    return nil if nodes.empty?
    return "a single node (#{nodes.first}): no peers, nothing replicated between nodes; its replicated jobs and the rest still checked" if nodes.one?
    "#{nodes.size} nodes (#{nodes.join(', ')}), this one #{node}"
  end

  private

  # Replication alone: the app's mailer's own from (config.parent_mailer's
  # default from:), when it has one
  def sender
    from = self.class.default[:from] if VueScaffold.replication_only?
    from.presence || email_address_with_name(VueScaffold.noreply_email, VueScaffold.site_title)
  end
end
