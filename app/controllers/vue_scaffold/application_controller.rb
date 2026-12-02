# Base for the gem's controllers: inherits from the host's base controller
# (config.parent_controller), so request context, locale and CSRF settings
# apply, and adds session checks and the scaffold adapter.
class VueScaffold::ApplicationController < VueScaffold.config.parent_controller.constantize
  include VueScaffold::Authentication
  include VueScaffold::Controller
end
