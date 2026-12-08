require 'test_helper'

# Columns get their translated name as their label, a plain one named *_id
# too (a session_id, a tenant_id); an association's key never (its own
# column shows it).
class ColumnLabelsTest < ScaffoldTestCase
  test 'a plain *_id column labeled, an association key left to its association' do
    assert_equal 'Session', VueScaffold::Session.vs_normalized_config['columns']['session_id']['label']
    membership = VueScaffold::Membership.vs_normalized_config['columns']
    assert_nil membership.dig('group_id', 'label')
    assert membership.dig('group', 'label').present?
    assert_equal 'Item type', VueScaffold::Permission.vs_normalized_config['columns']['item_type']['label'] # (a polymorphic type: labeled as before)
  end
end
