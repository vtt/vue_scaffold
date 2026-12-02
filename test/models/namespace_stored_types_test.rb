require 'test_helper'

# Data from before the gem's models were namespaced stores them plainly
# ("User", "Comment"); VueScaffold.namespace_stored_types! renames them once.
class NamespaceStoredTypesTest < ActiveSupport::TestCase
  setup { @data = GemData.build }

  def sql(statement) = ActiveRecord::Base.connection.execute(statement)

  test 'plain names in type columns, menu links and deleted rows get the namespace' do
    group, member = @data[:group], @data.member
    audit = VueScaffold::Audit.generate(event: 'updated', item_type: 'VueScaffold::User', item_id: member.id)
    grant = group.permissions.create!(name: 'read', item: group, permissible_self: true)
    note = VueScaffold::Comment.create!(user: @data.admin, commentable: @data[:comment], text: 'a reply')
    menu = VueScaffold::Menu.create!(name: 'legacy.cache', label: 'Clear', link: 'VueScaffold::Configuration#clear_cache')
    deleted = VueScaffold::Audit.generate(event: 'deleted', item_type: 'VueScaffold::Permission', item_id: SecureRandom.uuid,
                                          object_data: { attributes: { 'item_type' => 'Group', 'name' => 'read' } })
    # as an older version stored them
    sql("UPDATE admin.audits SET item_type = 'User' WHERE id = '#{audit.id}'")
    sql("UPDATE admin.permissions SET item_type = 'Group' WHERE id = '#{grant.id}'")
    sql("UPDATE admin.comments SET commentable_type = 'Comment' WHERE id = '#{note.id}'")
    sql("UPDATE admin.menus SET link = 'Configuration#clear_cache' WHERE id = '#{menu.id}'")

    counts = VueScaffold.namespace_stored_types!
    assert_operator counts['audits.item_type'], :>=, 1
    assert_equal [ 1, 1, 1, 1 ], counts.values_at('permissions.item_type', 'comments.commentable_type', 'menus.link', 'audits.data.item_type')
    assert_equal 'VueScaffold::User', audit.reload.item_type
    assert_equal group, grant.reload.item
    assert_equal @data[:comment], note.reload.commentable
    assert_equal 'VueScaffold::Configuration#clear_cache', menu.reload.link
    assert_equal 'VueScaffold::Group', deleted.reload.data.dig('attributes', 'item_type') # what the recycle bin re-inserts
    assert_equal [ 0 ], VueScaffold.namespace_stored_types!.values.uniq # once is enough
  end

  test 'other names are left as they are' do
    assert_equal 'VueScaffold::User', VueScaffold.namespaced_type('User')
    assert_equal 'VueScaffold::Translation#download', VueScaffold.namespaced_type('Translation#download')
    assert_equal 'Project', VueScaffold.namespaced_type('Project')
    assert_equal 'Email::Domain', VueScaffold.namespaced_type('Email::Domain')
    assert_equal 'https://example.org', VueScaffold.namespaced_type('https://example.org')
  end
end
