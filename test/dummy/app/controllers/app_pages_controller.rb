# An app at a fixed path (as a host's own client at /): its language the
# user's or the browser's, never a locale in its path (vs_locale_in_path).
class AppPagesController < ApplicationController
  include VueScaffold::Authentication
  allow_unauthenticated_access
  self.vs_locale_in_path = false

  def show = render(plain: "app #{I18n.locale}")
end
