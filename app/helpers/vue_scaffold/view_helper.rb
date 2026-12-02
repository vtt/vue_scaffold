# For the host's scaffold layout, as meta tags: login endpoints the Vue client
# needs when the session is not authenticated (login form post, single
# sign-on, password reset), and client settings from Configuration.
module VueScaffold::ViewHelper
  # The color theme for the page's <html data-vs-theme="...">, so it shows in
  # the right colors before the client starts: the signed-in user's choice,
  # else the site's (site_theme).
  def vue_scaffold_theme
    user = controller.respond_to?(:current_user, true) ? controller.send(:current_user) : nil
    VueScaffold.theme_for(user)
  end

  def vue_scaffold_meta_tags
    urls = Rails.application.routes.url_helpers
    safe_join([
      tag.meta(name: 'vs-cable', content: VueScaffold.config.cable_path), # where the client's socket connects
      tag.meta(name: 'vs-mount', content: VueScaffold.config.mount_path), # paths the client builds (help) start with it
      tag.meta(name: 'vs-session-url', content: urls.sessions_path(locale: I18n.locale)),
      tag.meta(name: 'vs-session-reset-password', content: urls.reset_password_sessions_path(locale: I18n.locale)),
      tag.meta(name: 'vs-session-sso', content: VueScaffold::Security.sso_url(request).to_s),
      # the login form shows before the client has translations
      tag.meta(name: 'vs-session-sso-label', content: I18n.t('security.texts.sso_connect')),
      # settings the client uses (panel_popout, ...); changes are pushed (VueScaffold::Live)
      tag.meta(name: 'vs-settings', content: VueScaffold::Models::Configuration.client_settings.to_json)
    ], "\n")
  end
end
