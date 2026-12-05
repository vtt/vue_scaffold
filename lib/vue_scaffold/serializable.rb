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
    # The export file (VueScaffold::Serialization) of the records
    # of `scope` (default: all) that `user` may serialize, as text; for a
    # large export, stream it with Serialization::Exporter#each_line.
    def serialization_export(user:, scope: nil)
      VueScaffold::Serialization::Exporter.new(user).export(self, scope || unscoped)
    end

    # How a file's columns differ from this database's (see
    # Serialization::Importer#schema_changes: it reads the file's header and
    # schema only); raises Serialization::Error for a file that can't be read.
    # file: its text (a String is always content), its path (a Pathname) or an IO.
    def serialization_schema_changes(file, user:)
      VueScaffold::Serialization::Importer.new(user).schema_changes(self, file)
    end

    # Restores a file right away (the Import action runs this in a background
    # job, VueScaffold::ImportJob); all or nothing. `overwrite`: update
    # records that exist already (else they are kept and counted as skipped).
    # `parent` and `association` (the parent's has_many reflection) place the
    # records under that parent. Returns a result with counts per model and
    # errors. file: its text, its path (a Pathname) or an IO.
    def serialization_import(file, user:, overwrite: false, parent: nil, association: nil)
      VueScaffold::Serialization::Importer.new(user, overwrite: overwrite).import(self, file, parent: parent, association: association)
    end
  end
end
