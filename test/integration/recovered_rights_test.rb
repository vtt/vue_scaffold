require 'test_helper'

# Grants and groups brought back from the recycle bin take effect at once,
# as when they were made: the cached rights of their users are rebuilt.
class RecoveredRightsTest < ScaffoldTestCase
  def recover(record)
    audit = VueScaffold::Audit.unscoped.where(item_type: record.class.name, item_id: record.id, event: 'deleted').first
    assert_equal 200, scaffold(:post, "/en/#{record.class.vs_path}/#{audit.id}/recycle_recover").status
  end

  test 'a recovered deny applies at once, without waiting for the cache' do
    deny = data[:group].permissions.create!(name: 'read', item: data[:task], permissible_self: false, permissible_descendants: false, enabled: true)
    sign_in(data.admin)
    assert_equal 200, scaffold(:delete, "/en/permissions/#{deny.id}", { lock_version: deny.lock_version }).status
    as(data.member)
    assert_equal 1, items(scaffold(:get, '/en/tasks')).size                   # (cached: the task readable)
    as(data.admin)
    recover(deny)
    as(data.member)
    assert_empty items(scaffold(:get, '/en/tasks')).to_a
  end

  test "a recovered grant of Anonymous's applies to visitors at once" do
    anonymous = VueScaffold::Group.unscoped.find(VueScaffold::Models::Group::ANONYMOUS_ID)
    grant = anonymous.permissions.create!(name: 'read', item_type: 'Project', permissible_self: true, permissible_descendants: false, enabled: true)
    sign_in(data.admin)
    assert_equal 200, scaffold(:delete, "/en/permissions/#{grant.id}", { lock_version: grant.lock_version }).status
    assert_empty Project.authorized_query(nil).to_a                            # (cached: nothing)
    recover(grant)
    assert_equal Project.count, Project.authorized_query(nil).count
  end
end
