# A platform model of the gem (behaviour: VueScaffold::Models::Language).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Language.include(MyLanguageExtensions) }
class VueScaffold::Language < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Language
end
