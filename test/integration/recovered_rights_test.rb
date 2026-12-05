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

  def project_rights(user, *names)
    group = VueScaffold::Group.create!(name: "Rights of #{user.login}", enabled: true)
    VueScaffold::Membership.create!(user: user, group: group, enabled: true)
    names.each { |name| group.permissions.create!(name: name, item_type: 'Project', permissible_self: true, permissible_descendants: true, enabled: true) }
    bump(user)
    group
  end

  test "a record's own grants go with it and come back with it, whoever may delete and recover it" do
    gemini = data[:other_project]
    others = VueScaffold::Group.create!(name: 'Others', enabled: true)
    grant = others.permissions.create!(name: 'read', item: gemini, permissible_self: true, enabled: true) # (someone else's grant on it)
    project_rights(data.member, 'read', 'delete', 'recycle', 'recover')
    sign_in(data.member)
    result = scaffold(:delete, "/en/projects/#{gemini.id}", { lock_version: gemini.reload.lock_version })
    assert_nil result.body['_message_'], result.body['_message_'].inspect
    assert_not Project.exists?(gemini.id)
    assert_not VueScaffold::Permission.exists?(grant.id)                         # gone with it
    recover(gemini)
    assert Project.exists?(gemini.id)
    assert VueScaffold::Permission.find(grant.id).enabled                         # back with it, as it was
  end

  test "a group admin's recovery brings back no more than the parent group holds now" do
    gemini = data[:other_project]
    parent = data[:group]                                                       # the member administers it
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)
    parent_grant = parent.permissions.create!(name: 'update', item_type: 'Project', permissible_self: true, permissible_descendants: true, enabled: true) # every project
    child = VueScaffold::Group.create!(name: 'Apollo: helpers', parent: parent, enabled: true)
    child_grant = child.permissions.create!(name: 'update', item: gemini, permissible_self: true, enabled: true) # covered by the parent's
    project_rights(data.member, 'read', 'delete', 'recycle', 'recover')
    sign_in(data.admin)
    assert_equal 200, scaffold(:delete, "/en/projects/#{gemini.id}", { lock_version: gemini.reload.lock_version }).status
    VueScaffold::Permission.unscoped.where(id: parent_grant.id).delete_all       # (meanwhile the parent group lost it; it was in the bin)
    as(data.member)
    recover(gemini)
    assert Project.exists?(gemini.id)
    assert_not VueScaffold::Permission.find(child_grant.id).enabled              # beyond the parent now: off
  end
end

