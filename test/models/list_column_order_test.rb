require 'test_helper'

# The default list order: Notes, then audits, updated_by and updated_at, last (the
# recycle bin adds Deleted at after them). A list order in the model's
# vs_config is kept as written, the columns the gem adds following it.
class ListColumnOrderTest < ActiveSupport::TestCase
  def merged(columns, configured:)
    config = Project.vs_normalized_config.deep_dup
    config['list']['columns'] = columns
    Project.define_singleton_method(:vs_list_order?) { configured } # (as if vs_config gave a list order, or none)
    Project.vs_config_merge(config)['list']['columns'].map(&:to_s)
  ensure
    Project.singleton_class.remove_method(:vs_list_order?)
  end

  test 'without a list order of the model: Notes, audits, updated_by, updated_at last' do
    assert_equal %w[name budget notes audits updated_by updated_at], merged(%w[name updated_at budget notes], configured: false)
  end

  test 'with one: its columns where it puts them, the added ones after, in that order' do
    assert_equal %w[updated_at name budget notes audits updated_by], merged(%w[updated_at name budget], configured: true)
    assert_equal %w[name notes budget audits updated_by updated_at], merged(%w[name notes budget], configured: true)
  end

  test 'the gem models list their own columns, then notes, audits, updated_by, updated_at' do
    assert_equal %w[notes audits updated_by updated_at], VueScaffold::Group.vs_normalized_config['list']['columns'].last(4)
    assert_equal 'created_at', VueScaffold::Audit.vs_normalized_config['list']['columns'].first # (its own order)
  end

end

# A column's `required`: NOT NULL by default; a model's own says otherwise
# (a nullable column its form must fill, a NOT NULL one the server fills in).
class ColumnRequiredTest < ActiveSupport::TestCase
  def built(columns)
    original = Project.method(:vs_config)
    Project.define_singleton_method(:vs_config) { original.call.deep_dup.tap { |config| config[:columns] = (config[:columns] || {}).merge(columns) } }
    Project.send(:vs_build_normalized_config)['columns']
  ensure
    Project.define_singleton_method(:vs_config, original)
  end

  test 'NOT NULL by default; declared, as declared' do
    assert_equal [ true, false ], built({}).values_at('name', 'budget').map { |column| column['required'] }
    assert_equal [ false, true ], built(name: { required: false }, budget: { required: true }).values_at('name', 'budget').map { |column| column['required'] }
  end
end

class RecycleListColumnOrderTest < ScaffoldTestCase
  test 'the recycle bin: Deleted at after them' do
    sign_in(data.admin)
    columns = scaffold(:get, '/en/projects/recycle_list').body.dig('_scaffold_', 'config', 'list', 'columns')
    assert_equal %w[updated_by updated_at deleted_at], columns.last(3)
  end
end
