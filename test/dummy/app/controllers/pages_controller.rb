# An app's own pages (plain MVC), behind the sign-in pages
# (VueScaffold::Authentication), for the tests.
class PagesController < ApplicationController
  include VueScaffold::Authentication
  allow_unauthenticated_access only: :home

  def home = render(plain: "home #{current_user&.login}")

  def secret
    respond_to do |format|
      format.html { render plain: "secret #{current_user.login}" }
      format.json { render json: { login: current_user.login } }
    end
  end

  def update = redirect_to('/secret', status: :see_other)

  # who the page acts as: the person signed in (a site admin simulating
  # someone: still the admin here, vs_simulation off)
  def whoami = render(plain: (current_user.simulated_user || current_user).login)
end
