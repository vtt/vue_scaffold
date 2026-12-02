# A platform model of the gem (behaviour: VueScaffold::Models::Comment).
# An app adds to it from an initializer, e.g.
#   Rails.application.config.to_prepare { VueScaffold::Comment.include(MyCommentExtensions) }
class VueScaffold::Comment < VueScaffold::ApplicationRecord
  include VueScaffold::Models::Comment
end
