# For the host's scaffold layout, as meta tags: login endpoints the Vue client
# needs when the session is not authenticated (login form post, single
# sign-on, password reset), and client settings from Configuration.
module VueScaffold::ViewHelper
  def vue_scaffold_meta_tags
    urls = Rails.application.routes.url_helpers
    safe_join([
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
