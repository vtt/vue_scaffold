# An app's page that opts in to the gem's Simulate user (vs_simulation).
class SimulatingPagesController < ApplicationController
  include VueScaffold::Authentication
  self.vs_simulation = true

  def whoami = render(plain: (current_user.simulated_user || current_user).login)
end
