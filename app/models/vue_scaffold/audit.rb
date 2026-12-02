# A platform model of the gem (behaviour: VueScaffold::Models::Audit).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Audit.include(MyAuditExtensions) }
class VueScaffold::Audit < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Audit
end
