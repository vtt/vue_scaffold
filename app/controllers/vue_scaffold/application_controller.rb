# Base for the gem's controllers: inherits from the host's base controller
# (config.parent_controller), so request context, locale and CSRF settings
# apply, and adds session checks and the scaffold adapter.
class VueScaffold::ApplicationController < VueScaffold.config.parent_controller.constantize
  self.vs_simulation = true # (the gem's screens: a site admin's Simulate user applies)
  include VueScaffold::Authentication
  include VueScaffold::OriginCheck # (whether or not the app's base controller has it: sign-in, logout)
  include VueScaffold::Controller
  # no sign-in required: the Vue client signs in with its dialog, in front of
  # the screen (and the app's own pages, with VueScaffold::Authentication, must
  # not send these to the sign-in page)
  allow_unauthenticated_access
end
