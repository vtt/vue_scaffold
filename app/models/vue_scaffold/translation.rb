# A platform model of the gem (behaviour: VueScaffold::Models::Translation).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Translation.include(MyTranslationExtensions) }
class VueScaffold::Translation < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Translation
end
