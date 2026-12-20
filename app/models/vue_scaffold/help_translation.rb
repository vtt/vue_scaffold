# A platform model of the gem (behaviour: VueScaffold::Models::HelpTranslation).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::HelpTranslation.include(MyHelpTranslationExtensions) }
class VueScaffold::HelpTranslation < VueScaffold::ApplicationRecord
  include VueScaffold::Models::HelpTranslation
end
