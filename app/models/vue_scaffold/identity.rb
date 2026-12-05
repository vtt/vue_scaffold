# A platform model of the gem (behaviour: VueScaffold::Models::Identity).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Identity.include(MyIdentityExtensions) }
class VueScaffold::Identity < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Identity
end
