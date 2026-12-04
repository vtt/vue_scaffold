# Export and import (backup and restore) of a model's records with
# everything below them; the format is described in VueScaffold::Serialization.
#
#   class Project < ApplicationRecord
#     include VueScaffold::Serializable
#     self.serialization_skip_columns = %w[cached_total]        # optional
#     self.serialization_skip_associations = %w[activity_logs]  # optional
#   end
#
# Including it adds the built-in Export and Import actions to the model's
# screen (permissions "serialize" and "deserialize").
module VueScaffold::Serializable
  extend ActiveSupport::Concern
  included do
    cattr_accessor :serialization_skip_columns
    cattr_accessor :serialization_skip_associations
  end

  class_methods do
    # JSON text of the records of `scope` (default: all) that `user` may serialize.
    def serialization_export(user:, scope: nil)
      VueScaffold::Serialization::Exporter.new(user).export(self, scope || unscoped)
    end

    # Restores a document; all or nothing. `overwrite`: update records that
    # exist already (else they are kept and counted as skipped). `parent` and
    # `association` (the parent's has_many reflection) place the records under
    # that parent. Returns a result with counts per model and errors.
    # How the document's columns differ from this database's (see
    # Serialization::Importer#schema_changes); raises Serialization::Error
    # for a file that can't be read.
    def serialization_schema_changes(data, user:)
      VueScaffold::Serialization::Importer.new(user).schema_changes(self, data)
    end

    def serialization_import(data, user:, overwrite: false, parent: nil, association: nil)
      VueScaffold::Serialization::Importer.new(user, overwrite: overwrite).import(self, data, parent: parent, association: association)
    end
  end
end
