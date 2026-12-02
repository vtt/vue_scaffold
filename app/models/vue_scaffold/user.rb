# A platform model of the gem (behaviour: VueScaffold::Models::User).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::User.include(MyUserExtensions) }
class VueScaffold::User < VueScaffold::ApplicationRecord
  include VueScaffold::Models::User
end
