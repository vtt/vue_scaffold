# A platform model of the gem (behaviour: VueScaffold::Models::Group).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Group.include(MyGroupExtensions) }
class VueScaffold::Group < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Group
end
