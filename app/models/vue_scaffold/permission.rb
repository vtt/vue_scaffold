# A platform model of the gem (behaviour: VueScaffold::Models::Permission).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Permission.include(MyPermissionExtensions) }
class VueScaffold::Permission < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Permission
end
