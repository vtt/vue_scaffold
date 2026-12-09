# An app's own frontend with its own single sign-on (vs_sso): stricter
# than config.sso's defaults for sign-ins started from it.
class FrontendPagesController < ApplicationController
  include VueScaffold::Authentication
  allow_unauthenticated_access only: :providers
  vs_sso link_email: false, signup: false

  def providers = render(json: params[:failure_to] ? vs_sso_providers(return_to: '/frontend?in=1', failure_to: params[:failure_to]) : vs_sso_providers)
  def link = render(json: { path: vs_sso_link_path(params[:provider].presence || VueScaffold::SSO.providers.keys.first) })
end
