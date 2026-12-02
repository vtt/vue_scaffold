# A platform model of the gem (behaviour: VueScaffold::Models::Session).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Session.include(MySessionExtensions) }
class VueScaffold::Session < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Session
end
