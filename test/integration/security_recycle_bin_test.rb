require 'test_helper'

# The recycle bins of the platform's models: group admins see, recover and
# expunge what they could delete (the groups below theirs and those groups'
# permissions), recovering as they could create it; managers, the
# memberships of their groups, never immutable users'. Deleted users:
# managers and admins see them (but immutable ones) and recover them, in no
# group; only site admins expunge them.
class SecurityRecycleBinTest < ScaffoldTestCase
  setup do
    @team = data[:group]                                              # the member administers it
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)
  end

  def child(name, parent = @team) = VueScaffold::Group.create!(name: name, parent: parent, enabled: true)
  def grant(group, name = 'read') = VueScaffold::Permission.create!(group: group, name: name, item: data[:project], permissible_self: true, permissible_descendants: true, enabled: true)
  def deleted_audit(record) = VueScaffold::Audit.unscoped.where("(meta ->> 'recycled') IS NULL").find_by!(item_type: record.class.name, item_id: record.id, event: 'deleted', parent_id: nil) # (in the bin)
  def closed_by(audit, event) = VueScaffold::Audit.unscoped.find_by(event: event, item_type: audit.item_type, item_id: audit.item_id, parent_id: nil)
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
    assert_equal [ 'deleted', 'expunged' ], [ audit.reload.event, audit.meta['recycled'] ] # (the deletion as written, out of the bin)
    assert_equal audit.id, closed_by(audit, 'expunged').data['audit_id']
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

  test 'group managers see deleted users but immutable ones, recover them in no group, and never expunge them' do
    data[:membership].update!(role: VueScaffold::Membership::MANAGER)
    agent = user('agent')
    membership = VueScaffold::Membership.create!(group: @team, user: agent, enabled: true)
    robot = user('robot', immutable: true)
    boss = user('boss', admin: true)
    sign_in(data.admin)
    [ agent, robot, boss ].each { |u| assert_equal 200, delete('/en/users', u).status }
    as(data.member)
    assert_equal [ deleted_audit(agent).id, deleted_audit(boss).id ].sort, listed('/en/users').sort
    assert_equal 404, recover('/en/users', deleted_audit(robot)).status
    assert_includes [ 403, 404 ], scaffold(:delete, "/en/users/#{deleted_audit(agent).id}/recycle_expunge").status
    assert_equal 'deleted', deleted_audit(agent).event
    assert_match(/not authorized|unauthorized/i, recover('/en/users', deleted_audit(boss)).body.dig('_message_', 'text').to_s) # a site admin: site admins only
    assert_not VueScaffold::User.exists?(boss.id)
    result = recover('/en/users', deleted_audit(agent))
    assert_equal 200, result.status
    assert_nil result.body['_message_']
    assert VueScaffold::User.exists?(agent.id)
    assert_empty VueScaffold::Membership.where(user_id: agent.id) # back in no group
    # its membership stays deleted, now in the memberships' recycle bin (the manager's group: theirs to recover)
    entry = VueScaffold::Audit.unscoped.find_by!(item_type: 'VueScaffold::Membership', item_id: membership.id, event: 'deleted')
    assert_equal [ "deleted", VueScaffold::Audit.unscoped.find_by!(item_type: "VueScaffold::User", item_id: agent.id, event: "deleted").id, "true" ],
                 [ entry.event, entry.parent_id, entry.meta['detached'] ] # (still under the user's entry, as written: marked left out, in meta)
    assert_includes listed('/en/memberships'), entry.id
    assert_equal 200, recover('/en/memberships', entry).status
    assert VueScaffold::Membership.exists?(membership.id)
  end

  test 'site admins expunge deleted users' do
    agent = user('agent')
    sign_in(data.admin)
    assert_equal 200, delete('/en/users', agent).status
    audit = deleted_audit(agent)
    assert_equal 200, scaffold(:delete, "/en/users/#{audit.id}/recycle_expunge").status
    assert_equal 'expunged', audit.reload.meta['recycled']
    assert_equal [ audit.id, 'Agent' ], closed_by(audit, 'expunged').data.values_at('audit_id', 'label')
  end
end
