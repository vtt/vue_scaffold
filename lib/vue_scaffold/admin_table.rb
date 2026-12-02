# Points a platform model at its table in the gem's schema (admin.<table>).
# Included first, so concerns that read the table (e.g. Auditable) see it.
module VueScaffold::AdminTable
  extend ActiveSupport::Concern

  included do
    self.table_name = "#{VueScaffold::SCHEMA}.#{name.demodulize.underscore.pluralize}"
  end
end
