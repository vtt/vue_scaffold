require 'test_helper'

# Who created and last updated a record live in the gem's own jsonb column
# __vs_data__, which the gem adds to an audited model's table itself: the
# host app needs no particular column.
class AuditableColumnTest < ActiveSupport::TestCase
  COLUMN = VueScaffold::Auditable::COLUMN

  setup { @data = GemData.build }

  test 'scaffold :auditing adds the column to a table without it, and makes the model audited' do
    connection = ActiveRecord::Base.connection
    connection.execute(%(ALTER TABLE public.tasks DROP COLUMN "#{COLUMN}"))
    connection.schema_cache.clear_data_source_cache!('public.tasks') # Task read its columns already
    probe = Class.new(ApplicationRecord) { self.table_name = 'public.tasks'; def self.name = 'ProbeTask' }
    assert_not probe.columns_hash.key?(COLUMN)
    probe.scaffold :auditing
    assert probe.include?(VueScaffold::Auditable)
    assert_equal :jsonb, probe.columns_hash[COLUMN].type
    assert_nil VueScaffold::Auditable.ensure_column(probe) # there already: nothing to do
  ensure
    probe&.instance_variable_set(:@vs_scaffolded, false) # out of other tests' screens and audits
    VueScaffold::Paths.reset!
  end

  test 'every audited model has the column after boot' do
    audited = ActiveRecord::Base.descendants.select do |model| # (other tests' throwaway models: no table, not scaffolded)
      model.include?(VueScaffold::Auditable) && !model.abstract_class? && model.name && model.try(:vs_scaffolded?) && model.table_exists?
    end
    assert_operator audited.size, :>, 8
    assert_equal [], audited.reject { |model| model.columns_hash.key?(COLUMN) }.map(&:name)
  end

  test 'created_by and updated_by are kept in __vs_data__, not in the model data' do
    project = nil
    VueScaffold::Audit.set(operator: 'creator') { project = Project.create!(name: 'Audited') }
    assert_equal({ 'created_by' => 'creator' }, project.reload[COLUMN])
    VueScaffold::Audit.set(operator: 'editor') { project.update!(name: 'Audited again') }
    assert_equal [ 'creator', 'editor' ], [ project.reload.created_by, project.updated_by ]
    assert_not project.has_attribute?('data') # the app needs no column of its own
  end

  test 'the column is never on screen nor exported' do
    config = Project.vs_normalized_config
    assert_not config['columns'].key?(COLUMN)
    assert_not [ config['create']['columns'], config['update']['columns'], config['list']['columns'] ].flatten.map(&:to_s).include?(COLUMN)
    assert_includes VueScaffold::Serialization::SKIP_COLUMNS, COLUMN
  end
end

class PathsRegistryTest < ActiveSupport::TestCase
  test 'a scaffolded class without a constant is not addressable' do
    loose = Class.new(ApplicationRecord) { self.table_name = 'public.tasks'; def self.name = 'LooseTask' }
    loose.scaffold :auditing
    VueScaffold::Paths.reset!
    assert_not_includes VueScaffold::Paths.registry.values, loose
    assert_includes VueScaffold::Paths.registry.values, Task
  ensure
    loose&.instance_variable_set(:@vs_scaffolded, false)
    VueScaffold::Paths.reset!
  end
end
