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
    assert_equal 'updated_at', VueScaffold::Audit.vs_normalized_config['list']['columns'].first # (its own order)
  end

end

class RecycleListColumnOrderTest < ScaffoldTestCase
  test 'the recycle bin: Deleted at after them' do
    sign_in(data.admin)
    columns = scaffold(:get, '/en/projects/recycle_list').body.dig('_scaffold_', 'config', 'list', 'columns')
    assert_equal %w[updated_by updated_at deleted_at], columns.last(3)
  end
end
