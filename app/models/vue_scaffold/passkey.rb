# A platform model of the gem (behaviour: VueScaffold::Models::Passkey).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Passkey.include(MyPasskeyExtensions) }
class VueScaffold::Passkey < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Passkey
end
