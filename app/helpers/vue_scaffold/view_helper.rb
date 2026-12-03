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

  # A file column's file for the app's own pages (VueScaffold::Attachments):
  # where it is downloaded, uploaded to (POST, multipart "file") and removed
  # (DELETE); inline: true for an image's <img src>.
  #   <%= link_to vs_attachment(project, :contract)&.dig('filename'), vs_attachment_url(project, :contract) %>
  #   <%= image_tag vs_attachment_url(project, :logo, inline: true) if vs_attachment(project, :logo) %>
  def vs_attachment_url(record, column, inline: false) = VueScaffold::Attachments.url(record, column, inline: inline)

  # Its name, type, size and URL ({ 'filename', 'content_type', 'size', 'url' }), or nil
  def vs_attachment(record, column) = VueScaffold::Attachments.info(record, column.to_s)
end
