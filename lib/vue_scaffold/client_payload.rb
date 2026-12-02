# Data the Vue client keeps from responses: the navigation menu (per user)
# and the client-side translations. Each is sent only when the client's cache
# key differs from the current one.
module VueScaffold::ClientPayload
  module_function

  # The user menu's Theme entry: the site's theme (the user's own cleared)
  # and each theme of config.themes.
  def theme_menu
    url = ->(name) { "#{VueScaffold::User.vs_collection_path('theme')}?name=#{CGI.escape(name)}" }
    items = [ { label: I18n.t('scaffold.themes.default', default: 'Site default'), icon: 'fa-undo', enabled: true, display: 0, nohistory: true, url: url.call(''), theme: '' } ]
    VueScaffold.config.themes.each do |name|
      items << { label: I18n.t("scaffold.themes.#{name}", default: name.humanize), icon: 'fa-circle', enabled: true, display: 0, nohistory: true, url: url.call(name), theme: name }
    end
    { label: I18n.t('scaffold.themes.label', default: 'Theme'), icon: 'fa-palette', enabled: true, display: 0, nohistory: true, url: nil, items: items }
  end

  # "Pending group requests (n)": join requests the user may decide, opened
  # as the Memberships list searched for pending ones.
  def pending_requests_menu(count)
    searching = { columns: { status: { operator: 'equals', value1: VueScaffold::Membership::PENDING.to_s, value2: '' } }, text: '' }
    { label: "#{I18n.t('security.actions.pending_requests')} (#{count})", icon: 'fa-user-clock', enabled: true, display: 0, nohistory: false,
      url: "#{VueScaffold::Membership.vs_collection_path}?_searching_=#{CGI.escape(searching.to_json)}" }
  end

  def build(user:, current_user:, navbar_cache_key: nil, i18n_cache_key: nil)
    json = {}
    version = VueScaffold.config.cache_version.call
    # join requests to decide (the navbar changes when they come and go)
    pending = user && (user.admin? || user.managing_group_ids.any?) ? VueScaffold::Membership.pending_requests_for(user).count : 0
    navbar_key = "#{I18n.locale}/#{version}/#{user.try(:login)}/#{user == current_user}/#{user.try(:authorization_cache_key)}/#{pending}/#{VueScaffold::Menu.unscoped.pluck(Arel.sql("count(*),max(updated_at)")).first.map(&:to_i).join('/')}"
    json['_navbar_'] = VueScaffold.cache_fetch("navbar", navbar_key, current_user.try(:login)) do
      profile_menu = if user.nil?
        # a visitor: the profile answers 401, which opens the login dialog
        { label: I18n.t('security.actions.login'), icon: 'fa-sign-in-alt', enabled: true, display: 0, nohistory: true, url: VueScaffold::User.vs_collection_path('profile') }
      else
        { label: user.try(:name), icon: (user == current_user ? 'fa-user-cog' : 'fa-user-ninja'), enabled: true, display: 0, nohistory: true, url: VueScaffold::User.vs_collection_path('profile'),
          items: [ theme_menu, { label: (user == current_user ? I18n.t('security.actions.logout') : "#{I18n.t('security.actions.switch')}: #{current_user.try(:name)}"), enabled: true, display: 0, nohistory: true, url: Rails.application.routes.url_helpers.send('session_path', { locale: I18n.locale, id: 0 }), method: 'DELETE', icon: 'fa-sign-out-alt' } ] }
      end
      requests = pending.positive? ? [ pending_requests_menu(pending) ] : []
      { cache_key: navbar_key, start: VueScaffold::Menu.generate(user, VueScaffold::Menu.unscoped.where(enabled: true).to_a)[0] + requests + [ profile_menu ] }
    end unless navbar_key == navbar_cache_key
    # the theme the page shows (not cached: it follows the user's choice and the site setting)
    json['_navbar_'] = json['_navbar_'].merge(theme: { user: VueScaffold.user_theme(current_user), site: VueScaffold.site_theme }) if json['_navbar_']
    i18n_key = "#{I18n.locale}/#{version}"
    json['_i18n_'] = VueScaffold.cache_fetch("scaffold_i18n", i18n_key) do
      scaffold_translations = I18n.t('scaffold', locale: 'en')
      security_translations = I18n.t('security', locale: 'en')
      if I18n.locale.to_s != 'en'
        scaffold_translations = scaffold_translations.deep_merge(I18n.t('scaffold'))
        security_translations = security_translations.deep_merge(I18n.t('security'))
      end
      { cache_key: i18n_key, scaffold: scaffold_translations, security: security_translations }
    end unless i18n_key == i18n_cache_key
    json
  end
end
