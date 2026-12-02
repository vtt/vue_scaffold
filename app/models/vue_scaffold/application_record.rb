# Base of the gem's own models (VueScaffold::User, VueScaffold::Group, ...).
# They live in the gem's namespace, so an app's own User, Group or Comment
# never collides with them; their tables are in the admin schema.
#
# Each keeps the plain model name ("User", "Group") for URLs (/users),
# translations (activerecord.models.user) and labels; the class name
# (VueScaffold::User) is what polymorphic type columns store.
class VueScaffold::ApplicationRecord < ActiveRecord::Base
  self.abstract_class = true

  def self.model_name
    @vs_model_name ||= ActiveModel::Name.new(self, nil, name.demodulize)
  end
end
