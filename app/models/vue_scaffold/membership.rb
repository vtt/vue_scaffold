# A platform model of the gem (behaviour: VueScaffold::Models::Membership).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Membership.include(MyMembershipExtensions) }
class VueScaffold::Membership < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Membership
end
