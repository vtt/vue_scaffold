require 'test_helper'

# Group admins create child groups under the groups they administer and grant
# those groups permissions, never more than the parent group holds; when a
# group loses a permission its descendants lose it too. (Managers manage
# memberships only: group_roles_test.rb.)
class DelegationTest < ScaffoldTestCase
  setup do
    @team = data[:group]                                  # "Projects: Apollo", child of "Projects: Administrators"
    @top = @team.parent
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)    # the member is a group admin of it
    @project = data[:project]
  end

  def create_group(parent, name)
    scaffold(:post, '/en/groups', { parent_id: parent&.id, name: name, enabled: true })
  end

  def grant(group, name, item, own: false, descendants: false, item_type: item.class.name)
    scaffold(:post, '/en/permissions', { group_id: group.id, name: name, item_type: item_type, item_id: item&.id,
                                         permissible_self: own, permissible_descendants: descendants, enabled: true })
  end

  def child(name, parent = @team) = VueScaffold::Group.create!(name: name, parent: parent, enabled: true)

  # runs the block as `user` made the change (the cap applies to managers)
  def acting_as(user, &block) = VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: user, &block)

  test 'managers create child groups, at any depth, only under groups they manage' do
    sign_in(data.member)
    assert_equal 201, create_group(@team, 'Team: support').status
    support = VueScaffold::Group.find_by!(name: 'Team: support')
    assert_equal 201, create_group(support, 'Team: support / tier 2').status # deeper, seen at once (caches rebuilt)
    assert_equal 403, create_group(@top, 'Elsewhere').status                 # not managed
    assert_equal 403, create_group(nil, 'Root').status                      # top-level groups: admins only
  end

  test 'plain members cannot create groups' do
    data[:membership].update!(role: 0)
    sign_in(data.member)
    assert_equal 403, create_group(@team, 'Team: support').status
  end

  test 'managers edit and delete the groups below theirs, not their own' do
    support = child('Team: support')
    sign_in(data.member)
    assert_equal 200, scaffold(:put, "/en/groups/#{support.id}", { description: 'Support desk', lock_version: support.lock_version }).status
    assert_equal 403, scaffold(:put, "/en/groups/#{@team.id}", { description: 'Mine', lock_version: @team.lock_version }).status
    assert_equal 403, scaffold(:put, "/en/groups/#{support.id}", { parent_id: @top.id, lock_version: support.reload.lock_version }).status # out of reach
    assert_equal 403, scaffold(:delete, "/en/groups/#{@team.id}", { lock_version: @team.lock_version }).status
    assert_equal 200, scaffold(:delete, "/en/groups/#{support.id}", { lock_version: support.reload.lock_version }).status
    assert_not VueScaffold::Group.exists?(support.id)
  end

  test 'deleting a group deletes its subtree and its members lose that access at once' do
    support = child('Team: support')
    tier2 = child('Team: support / tier 2', support)
    VueScaffold::Permission.create!(group: support, name: 'read', item: @project, permissible_self: true, permissible_descendants: true)
    VueScaffold::Permission.create!(group: tier2, name: 'read', item: @project, permissible_self: true, permissible_descendants: true)
    agent = VueScaffold::User.create!(login: 'agent', name: 'Agent', email: 'agent@example.org', password: GemData::PASSWORD, enabled: true)
    VueScaffold::Membership.create!(user: agent, group: tier2, enabled: true)
    reset!
    sign_in(agent)
    assert_equal 1, scaffold(:get, '/en/projects').body['_scaffold_']['items'].size # caches warm
    support.destroy!
    assert_not VueScaffold::Group.exists?(tier2.id)
    assert_equal 403, scaffold(:get, '/en/projects').status
  end

  test 'a group cannot move under its own descendants' do
    support = child('Team: support')
    tier2 = child('Team: support / tier 2', support)
    assert_not support.update(parent: tier2)
    assert support.errors.key?(:parent)
  end

  test 'managers grant child groups only what the parent group holds' do
    support = child('Team: support')
    sign_in(data.member)
    assert_equal 201, grant(support, 'read', @project, own: true, descendants: true).status
    assert_equal 201, grant(support, 'create', @project, descendants: true).status
    refused = grant(support, 'update', @project, own: true)                 # the team holds update on its children only
    assert_equal 406, refused.status
    assert_match(/Projects: Apollo/, refused.body['errors'].to_s)
    assert_equal 406, grant(support, 'read', data[:other_project], own: true).status
    assert_equal 406, grant(support, 'read', nil, own: true, item_type: 'Project').status # model-wide
    assert_equal 201, grant(support, 'delete', @project).status              # a deny entry grants nothing
    assert_equal 403, grant(@team, 'read', data[:other_project], own: true).status # their own group: not theirs to change
    assert_equal 403, grant(@top, 'read', @project, own: true).status
  end

  test "the app's trusted write grants beyond the parent for a group admin its code authorized; the same grant by the admin: refused" do
    support = child('Team: support')
    beyond = -> { VueScaffold::Permission.new(group: support, name: 'update', item: @project, permissible_self: true, enabled: true) }
    acting_as(data.member) do
      assert_not beyond.().valid?                                             # (the team holds update on its children only)
      assert VueScaffold.trusted_write { beyond.().save }                     # (an action's own grant: its rule allowed it)
    end
  end

  test 'a grant on every record of a model covers a child grant on one of them (narrower fits; wider does not)' do
    VueScaffold::Permission.create!(group: @top, name: 'read', item_type: 'Project', permissible_self: true) # every project
    one = VueScaffold::Permission.new(group: @team, name: 'read', item: data[:other_project], permissible_self: true)
    assert VueScaffold::Delegation.covered?(one, @top.id)                                     # one project, under all of them
    every = VueScaffold::Permission.new(group: child('Team: support'), name: 'read', item_type: 'Project', permissible_self: true)
    assert_not VueScaffold::Delegation.covered?(every, @team.id)                               # every project, under some
  end

  # Mail: Administrators holds every domain, for their descendants; its
  # child group's grant on every alias (each belongs to a domain) is covered
  test "a grant on every record of a model is covered by the parent's on every record of the model they belong to, for their descendants, when none can be without one" do
    team = child('Team: every task')
    every_task = VueScaffold::Permission.new(group: team, name: 'read', item_type: 'Task', permissible_self: true, permissible_descendants: true, enabled: true)
    @team.permissions.create!(name: 'read', item_type: 'Project', permissible_self: true, permissible_descendants: true, enabled: true)
    assert_not VueScaffold::Delegation.covered?(every_task, @team.id)                                  # (a task may have no project: not every task is reached)
    required = Task.columns_hash['project_id'].dup.tap { |c| c.instance_variable_set(:@null, false) }
    columns = Task.columns_hash.merge('project_id' => required)
    Task.singleton_class.alias_method(:vs_test_columns_hash, :columns_hash)
    Task.define_singleton_method(:columns_hash) { columns }
    begin
      assert VueScaffold::Delegation.covered?(every_task, @team.id)                                    # every task belongs to a project, each reached
      @team.permissions.create!(name: 'read', item_type: 'Project', item_id: data[:other_project].id, permissible_self: true, permissible_descendants: false, enabled: true)
      assert_not VueScaffold::Delegation.covered?(every_task, @team.id)                                # (one project's descendants denied)
      @team.permissions.where(item_id: data[:other_project].id).delete_all
      @team.permissions.update_all(permissible_descendants: false)
      assert_not VueScaffold::Delegation.covered?(every_task, @team.id)                                # (the projects alone, not what's under them)
    ensure
      Task.singleton_class.alias_method(:columns_hash, :vs_test_columns_hash)
      Task.singleton_class.remove_method(:vs_test_columns_hash)
    end
  end

  test "a grant on every record doesn't fit under a parent that denies one of them, and a deny added later disables it" do
    VueScaffold::Permission.create!(group: @top, name: 'read', item_type: 'Project', permissible_self: true) # every project...
    deny = VueScaffold::Permission.create!(group: @top, name: 'read', item: data[:other_project], permissible_self: false, permissible_descendants: false) # ...but Gemini
    every = VueScaffold::Permission.new(group: @team, name: 'read', item_type: 'Project', permissible_self: true)
    assert_not VueScaffold::Delegation.covered?(every, @top.id)
    deny.destroy!
    every.save!
    assert VueScaffold::Delegation.covered?(every, @top.id)
    VueScaffold::Permission.create!(group: @top, name: 'read', item: data[:other_project], permissible_self: false, permissible_descendants: false) # denied again
    assert_not every.reload.enabled
  end

  test 'a site admin granting more than the parent group holds: saved, with a warning; the list marks it' do
    support = child('Team: support')
    sign_in(data.admin)
    result = grant(support, 'read', data[:other_project], own: true)                           # beyond the parent
    assert_equal 201, result.status
    assert_equal [ 'is-warning', 'Beyond the parent group' ], result.body['_message_'].values_at('css_class', 'label')
    assert_match(/parent group &#39;Projects: Apollo&#39;/, result.body['_message_']['text'])  # (escaped)
    assert_nil grant(support, 'read', @project, own: true).body['_message_']                  # within it: no warning
    rows = items(scaffold(:get, '/en/permissions', { _pagination_: { page: 1, size: 100 } }))
    beyond = rows.find { |r| r['id'] == VueScaffold::Permission.find_by!(group: support, item: data[:other_project]).id }['name']
    within = rows.find { |r| r['id'] == VueScaffold::Permission.find_by!(group: support, item: @project).id }['name']
    assert_match(/Exceeds what the parent group &#39;Projects: Apollo&#39; holds/, beyond['html']) # (escaped)
    assert_match(/color/, beyond['style'])
    assert_equal [ nil, 'Read' ], within.values_at('style', 'value') # (its label: security.permission_names)
  end

  test 'members of a child group get what was granted to it' do
    support = child('Team: support')
    sign_in(data.member)
    assert_equal 201, grant(support, 'read', @project, own: true, descendants: true).status
    agent = VueScaffold::User.create!(login: 'agent', name: 'Agent', email: 'agent@example.org', password: GemData::PASSWORD, enabled: true)
    VueScaffold::Membership.create!(user: agent, group: support, enabled: true)
    reset!
    sign_in(agent)
    projects = scaffold(:get, '/en/projects')
    assert_equal 200, projects.status
    assert_equal [ @project.id ], projects.body['_scaffold_']['items'].map { |row| row['id'] }
  end

  test 'a permission removed from a group is disabled in its descendants' do
    support = child('Team: support')
    tier2 = child('Team: support / tier 2', support)
    read = VueScaffold::Permission.create!(group: support, name: 'read', item: @project, permissible_self: true, permissible_descendants: true)
    deep = VueScaffold::Permission.create!(group: tier2, name: 'read', item: @project, permissible_self: true, permissible_descendants: false)
    deny = VueScaffold::Permission.create!(group: tier2, name: 'delete', item: @project, permissible_self: false, permissible_descendants: false)
    VueScaffold::Permission.find_by!(group: @team, name: 'read', item: @project).destroy!
    assert_not read.reload.enabled
    assert_not deep.reload.enabled
    assert deny.reload.enabled
  end

  test 'narrowing a permission disables what no longer fits below it' do
    support = child('Team: support')
    read = VueScaffold::Permission.create!(group: support, name: 'read', item: @project, permissible_self: true, permissible_descendants: true)
    VueScaffold::Permission.find_by!(group: @team, name: 'read', item: @project).update!(permissible_descendants: false)
    assert_not read.reload.enabled
  end

  test 'a group moved under another parent keeps only what fits there' do
    support = child('Team: support')
    read = VueScaffold::Permission.create!(group: support, name: 'read', item: @project, permissible_self: true, permissible_descendants: true)
    other_team = VueScaffold::Group.find_by!(name: "Projects: #{data[:other_project].name}")
    support.update!(parent: other_team)
    assert_not read.reload.enabled
  end

  test 'a manager re-enables a permission only when the parent covers it again' do
    support = child('Team: support')
    read = VueScaffold::Permission.create!(group: support, name: 'read', item: data[:other_project], permissible_self: true, enabled: false)
    acting_as(data.member) { assert_not read.update(enabled: true) }
    covering = VueScaffold::Group.find_by!(name: "Projects: #{data[:other_project].name}")
    VueScaffold::Membership.create!(user: data.member, group: covering, role: VueScaffold::Membership::ADMIN, enabled: true) # (theirs to administer too)
    support.update!(parent: covering)
    acting_as(data.member.reload) { assert read.update(enabled: true) }
  end

  test 'admins are not capped, and the cascade leaves their grants alone' do
    support = child('Team: support')
    sign_in(data.admin)
    assert_equal 201, grant(support, 'read', data[:other_project], own: true).status                 # beyond the parent
    assert_equal 201, grant(support, 'update', nil, own: true, item_type: 'Project').status  # model-wide
    delegated = VueScaffold::Permission.create!(group: support, name: 'read', item: @project, permissible_self: true)
    beyond = VueScaffold::Permission.find_by!(group: support, name: 'read', item: data[:other_project])
    VueScaffold::Permission.find_by!(group: @team, name: 'read', item: @project).destroy!
    assert_not delegated.reload.enabled        # it lost its cover
    assert beyond.reload.enabled               # an admin's grant was never covered: untouched
    acting_as(data.member) { assert beyond.update(description: 'kept') } # unrelated edits stay possible
  end

  test 'a group tree deleted with memberships and permissions comes back whole from the recycle bin' do
    support = child('Team: support')
    tier2 = child('Team: support / tier 2', support)
    tier3 = child('Team: support / tier 3', tier2)
    [ support, tier2, tier3 ].each { |g| VueScaffold::Permission.create!(group: g, name: 'read', item: @project, permissible_self: true, permissible_descendants: true) }
    agent = VueScaffold::User.create!(login: 'agent', name: 'Agent', email: 'agent@example.org', password: GemData::PASSWORD, enabled: true)
    [ support, tier3 ].each { |g| VueScaffold::Membership.create!(user: agent, group: g, enabled: true) }
    ids = { groups: [ support, tier2, tier3 ].map(&:id), permissions: VueScaffold::Permission.where(group_id: [ support, tier2, tier3 ]).ids,
            memberships: VueScaffold::Membership.where(group_id: [ support, tier3 ]).ids }
    sign_in(data.admin)
    assert_equal 200, scaffold(:delete, "/en/groups/#{support.id}", { lock_version: support.lock_version }).status
    assert_equal 0, VueScaffold::Group.where(id: ids[:groups]).count
    assert_equal 0, VueScaffold::Permission.where(id: ids[:permissions]).count
    assert_equal 0, VueScaffold::Membership.where(id: ids[:memberships]).count
    audit = scaffold(:get, '/en/groups/recycle_list').body.dig('_scaffold_', 'items').find { |row| row.to_s.include?('Team: support') }
    assert audit, 'deleted group should be in the recycle bin'
    assert_equal 200, scaffold(:post, "/en/groups/#{audit['id']}/recycle_recover").status
    assert_equal 3, VueScaffold::Group.where(id: ids[:groups]).count
    assert_equal ids[:permissions].sort, VueScaffold::Permission.where(id: ids[:permissions]).ids.sort
    assert_equal ids[:memberships].sort, VueScaffold::Membership.where(id: ids[:memberships]).ids.sort
    assert_equal tier2.id, VueScaffold::Group.find(tier3.id).parent_id
    reset!
    sign_in(agent)
    assert_equal 200, scaffold(:get, '/en/projects').status # access back at once
  end
end
