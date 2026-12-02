# A platform model of the gem (behaviour: VueScaffold::Models::Menu).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Menu.include(MyMenuExtensions) }
class VueScaffold::Menu < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Menu
end
