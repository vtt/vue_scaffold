# A platform model of the gem (behaviour: VueScaffold::Models::Configuration).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Configuration.include(MyConfigurationExtensions) }
class VueScaffold::Configuration < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Configuration
end
