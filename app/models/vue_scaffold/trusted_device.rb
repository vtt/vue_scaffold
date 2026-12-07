# A platform model of the gem (behaviour: VueScaffold::Models::TrustedDevice).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::TrustedDevice.include(MyTrustedDeviceExtensions) }
class VueScaffold::TrustedDevice < VueScaffold::ApplicationRecord
  include VueScaffold::Models::TrustedDevice
end
