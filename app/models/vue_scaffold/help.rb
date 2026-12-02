# A platform model of the gem (behaviour: VueScaffold::Models::Help).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Help.include(MyHelpExtensions) }
class VueScaffold::Help < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Help
end
