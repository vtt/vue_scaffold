require 'test_helper'

# The recycle bins of groups, permissions and memberships: group admins see,
# recover and expunge what they could delete (the groups below theirs and
# those groups' permissions), recovering as they could create it; managers,
# the memberships of their groups, never immutable users'.
class SecurityRecycleBinTest < ScaffoldTestCase
  setup do
    @team = data[:group]                                              # the member administers it
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)
  end

  def child(name, parent = @team) = VueScaffold::Group.create!(name: name, parent: parent, enabled: true)
  def grant(group, name = 'read') = VueScaffold::Permission.create!(group: group, name: name, item: data[:project], permissible_self: true, permissible_descendants: true, enabled: true)
  def deleted_audit(record) = VueScaffold::Audit.unscoped.find_by!(item_type: record.class.name, item_id: record.id, event: 'deleted', parent_id: nil)
  def listed(path) = items(scaffold(:get, "#{path}/recycle_list")).to_a.map { |row| row['id'] }
  def recover(path, audit) = scaffold(:post, "#{path}/#{audit.id}/recycle_recover")
  def delete(path, record) = scaffold(:delete, "#{path}/#{record.id}", { lock_version: record.reload.lock_version })

  test 'group admins recover the group trees they deleted, with their permissions and memberships' do
    support = child('Team: support')
    tier2 = child('Team: support / tier 2', support)
    [ support, tier2 ].each { |g| grant(g) }
    agent = user('agent')
    membership = VueScaffold::Membership.create!(group: tier2, user: agent, enabled: true)
    outside = child('Gemini: support', data[:other_group])
    sign_in(data.admin)
    assert_equal 200, delete('/en/groups', outside).status
    as(data.member)
    assert_equal 200, delete('/en/groups', support).status
    mine, theirs = deleted_audit(support), deleted_audit(outside)
    assert_equal [ mine.id ], listed('/en/groups')
    assert_equal 404, scaffold(:get, "/en/groups/#{theirs.id}/recycle_show").status
    assert_equal 404, recover('/en/groups', theirs).status
    assert_equal 404, scaffold(:delete, "/en/groups/#{theirs.id}/recycle_expunge").status
    assert_equal 200, scaffold(:get, "/en/groups/#{mine.id}/recycle_show").status
    result = recover('/en/groups', mine)
    assert_equal 200, result.status
    assert_nil result.body['_message_']
    assert_equal support.id, VueScaffold::Group.find(tier2.id).parent_id
    assert_equal 2, VueScaffold::Permission.where(group_id: [ support.id, tier2.id ]).count
    assert VueScaffold::Membership.exists?(membership.id)
    assert_equal 'deleted', theirs.reload.event
  end

  test "a tree holding what the group admin couldn't create stays in the bin" do
    support = child('Team: support')
    VueScaffold::Membership.create!(group: support, user: user('boss', admin: true), enabled: true) # a site admin's membership
    sign_in(data.admin) # (group admins can't delete it: deleting is refused the same way)
    assert_equal 200, delete('/en/groups', support).status
    as(data.member)
    result = recover('/en/groups', deleted_audit(support))
    assert result.body.dig('_message_', 'text').present?
    assert_not VueScaffold::Group.exists?(support.id)
  end

  test 'group admins expunge the groups they deleted' do
    support = child('Team: support')
    as(data.member)
    assert_equal 200, delete('/en/groups', support).status
    audit = deleted_audit(support)
    assert_equal 200, scaffold(:delete, "/en/groups/#{audit.id}/recycle_expunge").status
    assert_equal 'expunged', audit.reload.event
  end

  test 'group admins recover the permissions they deleted, no more than the parent group holds' do
    support = child('Team: support')
    mine = grant(support)
    theirs = grant(child('Gemini: support', data[:other_group]))
    sign_in(data.admin)
    assert_equal 200, delete('/en/permissions', theirs).status
    as(data.member)
    assert_equal 200, delete('/en/permissions', mine).status
    audit = deleted_audit(mine)
    assert_equal [ audit.id ], listed('/en/permissions')
    assert_equal 404, recover('/en/permissions', deleted_audit(theirs)).status
    assert_equal 200, recover('/en/permissions', audit).status
    assert VueScaffold::Permission.exists?(mine.id)
    assert_equal 200, delete('/en/permissions', mine).status
    VueScaffold::Permission.find_by!(group: @team, name: 'read', item: data[:project]).update!(permissible_descendants: false) # the parent's cover shrinks
    result = recover('/en/permissions', deleted_audit(mine))
    assert result.body.dig('_message_', 'text').present?
    assert_not VueScaffold::Permission.exists?(mine.id)
  end

  test "managers don't see deleted memberships of immutable users" do
    plain = VueScaffold::Membership.create!(group: @team, user: user('agent'), enabled: true)
    locked = VueScaffold::Membership.create!(group: @team, user: user('robot', immutable: true), enabled: true)
    sign_in(data.admin)
    [ plain, locked ].each { |m| assert_equal 200, delete('/en/memberships', m).status }
    as(data.member)
    assert_equal [ deleted_audit(plain).id ], listed('/en/memberships')
    assert_equal 404, recover('/en/memberships', deleted_audit(locked)).status
  end
end
