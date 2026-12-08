require 'test_helper'

# Group membership roles: member, manager and admin. A manager manages the
# memberships of the group and its subgroups (adding existing or new users),
# giving the member or manager role and leaving admin memberships alone. An
# admin also creates subgroups, grants their permissions and manages users.
class GroupRolesTest < ScaffoldTestCase
  setup do
    @team = data[:group]                      # "Projects: Apollo"
    @top = @team.parent                       # "Projects: Administrators"
    @sub = VueScaffold::Group.create!(name: 'Team: support', parent: @team, enabled: true)
    @member = data.member
    data[:membership].update!(role: VueScaffold::Membership::MANAGER) # the member manages the team
    @alice = person('alice')
    @bob = person('bob')
  end

  def person(login) = VueScaffold::User.create!(login: login, name: login.capitalize, email: "#{login}@example.org", password: GemData::PASSWORD, enabled: true)
  def add_user(group, params) = scaffold(:post, "/en/groups/#{group.id}/add_user", params)
  def add_membership(group, user, role) = scaffold(:post, '/en/memberships', { group_id: group.id, user_id: user.id, role: role, enabled: true })
  def update_membership(m, params) = scaffold(:put, "/en/memberships/#{m.id}", params.merge(lock_version: m.reload.lock_version))
  def offered_roles(result, column = 'role') = result.body.dig('_panel_', 'components').find { |c| c['column'] == column }&.dig('options', 'select')&.keys&.map(&:to_i)

  test 'a manager adds existing and new users to the group and its subgroups, as member or manager' do
    sign_in(@member)
    assert_equal 201, add_user(@team, { user_id: @alice.id }).status
    assert_equal 201, add_user(@sub, { user_id: @bob.id, role: VueScaffold::Membership::MANAGER }).status # a subgroup, as manager
    assert_equal VueScaffold::Membership::MANAGER, VueScaffold::Membership.find_by!(group: @sub, user: @bob).role
    assert_equal 201, add_user(@team, { login: 'carol', name: 'Carol', email: 'carol@example.org', password: GemData::PASSWORD, password_confirmation: GemData::PASSWORD, enabled: true }).status
    assert VueScaffold::Membership.joins(:user).exists?(group: @team, 'users.login': 'carol')     # a new user
    assert_equal 403, add_user(@top, { user_id: @alice.id }).status                  # not a group they manage
    assert_equal [ 0, 1 ], offered_roles(scaffold(:get, "/en/groups/#{@team.id}/add_user"))
  end

  test "Add user offers enabled users only: a site admin all of them, site admins among them; a manager neither site admins nor immutable users" do
    root = VueScaffold::User.create!(login: 'root2', name: 'Root2', email: 'root2@example.org', password: GemData::PASSWORD, enabled: true, admin: true)
    VueScaffold::User.create!(login: 'kiosk', name: 'Kiosk', email: 'kiosk@example.org', password: GemData::PASSWORD, enabled: true, immutable: true)
    offered = ->(group) { scaffold(:get, "/en/groups/#{group.id}/add_user").body.dig('_panel_', 'components').find { |c| c['column'] == 'user' }.dig('options', 'select').values }
    sign_in(data.admin)
    assert_includes offered.(@team), 'root2'                                         # (a site admin: offered, and added)
    assert_includes offered.(@team), 'kiosk'
    @alice.update!(enabled: false)
    assert_not_includes offered.(@team), 'alice'                                     # (disabled: offered to no one)
    @alice.update!(enabled: true)
    assert_equal 201, add_user(@team, { user_id: root.id }).status
    assert_not_includes offered.(@team), 'root2'                                     # (in it now)
    sign_in(@member)
    assert_not_includes offered.(@sub), 'root2'                                      # (a manager: never a site admin)
    assert_not_includes offered.(@sub), 'kiosk'
    assert_includes offered.(@sub), 'alice'
    VueScaffold::Membership.create!(group: @team, user: @alice, role: VueScaffold::Membership::MEMBER, enabled: true)
    sign_in(@alice.reload)
    assert_not_equal 200, scaffold(:get, "/en/groups/#{@team.id}/add_user").status        # (a plain member: no Add user)
  end

  test 'a manager cannot make anyone an admin, nor touch admin memberships' do
    sign_in(@member)
    assert_no_difference -> { VueScaffold::User.count } do
      assert_equal 403, add_user(@team, { login: 'dave', name: 'Dave', email: 'dave@example.org', password: GemData::PASSWORD, password_confirmation: GemData::PASSWORD, role: VueScaffold::Membership::ADMIN }).status
    end
    assert_equal 403, add_user(@team, { user_id: @alice.id, role: VueScaffold::Membership::ADMIN }).status
    assert_equal 403, add_membership(@team, @alice, VueScaffold::Membership::ADMIN).status
    assert_equal 201, add_membership(@team, @alice, VueScaffold::Membership::MEMBER).status
    alice = VueScaffold::Membership.find_by!(group: @team, user: @alice)
    assert_equal 403, update_membership(alice, { role: VueScaffold::Membership::ADMIN }).status   # no promoting to admin
    assert_equal 200, update_membership(alice, { role: VueScaffold::Membership::MANAGER }).status
    boss = VueScaffold::Membership.create!(group: @team, user: @bob, role: VueScaffold::Membership::ADMIN, enabled: true)
    assert_equal 403, update_membership(boss, { role: VueScaffold::Membership::MEMBER }).status   # no demoting an admin
    assert_equal 403, scaffold(:delete, "/en/memberships/#{boss.id}", { lock_version: boss.lock_version }).status
    assert VueScaffold::Membership.exists?(boss.id)
    assert_equal [ 0, 1 ], offered_roles(scaffold(:get, '/en/memberships/new', { _refresh_: { group_id: { value: @team.id } } }))
  end

  test 'a manager moves memberships only between groups they manage' do
    m = VueScaffold::Membership.create!(group: @sub, user: @alice, enabled: true)
    elsewhere = VueScaffold::Membership.create!(group: @top, user: @bob, enabled: true)
    sign_in(@member)
    assert_equal 403, update_membership(m, { group_id: @top.id }).status
    assert_equal 403, update_membership(elsewhere, { group_id: @team.id }).status
    assert_equal [ @sub.id, @top.id ], [ m.reload.group_id, elsewhere.reload.group_id ]
  end

  test 'a manager does not create or edit groups, grant permissions, or manage users outside their groups' do
    outsider = person('outsider').tap { |u| VueScaffold::Membership.create!(group: data[:other_group], user: u, enabled: true) }
    sign_in(@member)
    assert_equal 403, scaffold(:post, '/en/groups', { parent_id: @team.id, name: 'Team: new', enabled: true }).status
    assert_equal 403, scaffold(:put, "/en/groups/#{@sub.id}", { description: 'changed', lock_version: @sub.lock_version }).status
    assert_equal 403, scaffold(:post, '/en/permissions', { group_id: @sub.id, name: 'read', item_type: 'Project', item_id: data[:project].id, permissible_self: true, enabled: true }).status
    assert_equal 403, scaffold(:put, "/en/users/#{outsider.id}", { name: 'Changed', lock_version: outsider.lock_version }).status
    assert_equal 403, scaffold(:delete, "/en/users/#{outsider.id}", { lock_version: outsider.lock_version }).status
    assert_equal 200, scaffold(:get, '/en/users').status          # reads users, to add them
  end

  test 'a manager edits and deletes users in no group' do
    sign_in(@member)
    assert_equal 200, scaffold(:put, "/en/users/#{@alice.id}", { name: 'Changed', lock_version: @alice.lock_version }).status
    assert_equal 200, scaffold(:delete, "/en/users/#{@alice.id}", { lock_version: @alice.reload.lock_version }).status
    assert_not VueScaffold::User.exists?(@alice.id)
  end

  test 'an admin creates subgroups, grants their permissions, gives any role and edits admin memberships' do
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)
    boss = VueScaffold::Membership.create!(group: @team, user: @bob, role: VueScaffold::Membership::ADMIN, enabled: true)
    sign_in(@member)
    assert_equal 201, scaffold(:post, '/en/groups', { parent_id: @team.id, name: 'Team: new', enabled: true }).status
    assert_equal 201, add_user(@team, { user_id: @alice.id, role: VueScaffold::Membership::ADMIN }).status
    assert_equal 200, update_membership(boss, { role: VueScaffold::Membership::MEMBER }).status
    assert_equal [ 0, 1, 2 ], offered_roles(scaffold(:get, "/en/groups/#{@team.id}/add_user"))
    assert_equal 200, scaffold(:put, "/en/users/#{person('loner').id}", { name: 'Loner', lock_version: 0 }).status # a user without groups
  end

  test 'a plain member manages nothing' do
    data[:membership].update!(role: VueScaffold::Membership::MEMBER)
    sign_in(@member)
    assert_equal 403, add_user(@team, { user_id: @alice.id }).status
    assert_equal 403, add_membership(@team, @alice, VueScaffold::Membership::MEMBER).status
  end

  test "the groups list: top-level rows the person may read (a manager's own at their top), the rest under Children; a search finds every level" do
    groups = ->(params = {}) { items(scaffold(:get, '/en/groups', params)).map { |row| row['id'] } }
    sign_in(data.admin)
    assert_includes groups.call, @top.id
    assert_not_includes groups.call, @team.id                                       # (under its parent: opened from Children)
    assert_not_includes groups.call, @sub.id
    assert_includes groups.call(_searching_: { columns: {}, text: 'support' }), @sub.id # (a search: any depth)
    sign_in(@member)                                                                # (manages the team, can't read the top)
    assert_includes groups.call, @team.id                                           # (their own, at their top)
    assert_not_includes groups.call, @sub.id                                        # (under the team, which they read)
    assert_not_includes groups.call, @top.id
  end
end

# Group managers and admins edit the users of their groups (reset a password,
# change an email, ...), but never a site admin, and only users whose own
# rights they cover: a manager edits no group admin; a group admin edits
# admins only of the groups they administer.
class GroupUserEditingTest < ScaffoldTestCase
  setup do
    @team = data[:group]
    @top = @team.parent
    @sub = VueScaffold::Group.create!(name: 'Team: support', parent: @team, enabled: true)
    @other = VueScaffold::Group.create!(name: 'Elsewhere', enabled: true)
    @operator = data.member
    data[:membership].update!(role: VueScaffold::Membership::MANAGER)
  end

  def person(login, *memberships)
    user = VueScaffold::User.create!(login: login, name: login.capitalize, email: "#{login}@example.org", password: GemData::PASSWORD, enabled: true)
    memberships.each { |group, role| VueScaffold::Membership.create!(user: user, group: group, role: role, enabled: true) }
    user
  end

  def edit(user, params) = scaffold(:put, "/en/users/#{user.id}", params.merge(lock_version: user.reload.lock_version)).status

  test 'a manager resets the password and edits the fields of members of the group and its subgroups' do
    alice = person('alice', [ @sub, VueScaffold::Membership::MEMBER ])
    sign_in(@operator)
    assert_equal 200, edit(alice, { password: 'a brand new password 2', password_confirmation: 'a brand new password 2', email: 'alice@elsewhere.example' })
    assert alice.reload.authenticate('a brand new password 2')
    assert_equal 'alice@elsewhere.example', alice.email
    reset!
    post '/en/sessions', params: { login: 'alice', password: 'a brand new password 2' }, as: :json
    assert_response :ok
  end

  test 'a manager edits other managers of their groups, but no group admin anywhere, no site admin, no outsider' do
    sign_in(@operator)
    assert_equal 200, edit(person('mia', [ @team, VueScaffold::Membership::MANAGER ]), { name: 'Mia' })
    assert_equal 403, edit(person('ada', [ @sub, VueScaffold::Membership::ADMIN ]), { name: 'Ada' })                              # a group admin here
    assert_equal 403, edit(person('eve', [ @team, VueScaffold::Membership::MEMBER ], [ @other, VueScaffold::Membership::ADMIN ]), { name: 'Eve' }) # a group admin elsewhere
    assert_equal 403, edit(person('max', [ @team, VueScaffold::Membership::MEMBER ], [ @other, VueScaffold::Membership::MANAGER ]), { name: 'Max' }) # manages a group they do not
    assert_equal 403, edit(person('out', [ @other, VueScaffold::Membership::MEMBER ]), { name: 'Out' })                            # not in their groups
    site_admin = person('root', [ @team, VueScaffold::Membership::MEMBER ]).tap { |u| u.update_columns(admin: true) }
    assert_equal 403, edit(site_admin, { name: 'Root' })
    assert_equal 403, edit(data.admin, { name: 'Admin' })
    assert_equal 403, scaffold(:delete, "/en/users/#{person('del', [ @team, VueScaffold::Membership::MEMBER ]).id}").status # editing, not deleting
  end

  test 'two managers of a group: the one who is also a group admin elsewhere edits the other, not the other way round' do
    group1 = VueScaffold::Group.create!(name: 'Group 1', enabled: true)
    group2 = VueScaffold::Group.create!(name: 'Group 2', enabled: true)
    user1 = person('user1', [ group1, VueScaffold::Membership::MANAGER ])
    user2 = person('user2', [ group1, VueScaffold::Membership::MANAGER ], [ group2, VueScaffold::Membership::ADMIN ])
    sign_in(user1)
    assert_equal 403, edit(user2, { name: 'Changed by user1' })   # user2 is a group admin (of group2)
    reset!
    sign_in(user2)
    assert_equal 200, edit(user1, { name: 'Changed by user2' })   # user1 only manages group1, which user2 manages too
    assert_equal [ 'User2', 'Changed by user2' ], [ user2.reload.name, user1.reload.name ]
  end

  test 'a user added to the group can be edited at once' do
    sign_in(@operator)
    alice = person('alice', [ @other, VueScaffold::Membership::MEMBER ])
    assert_equal 403, edit(alice, { name: 'Alice' })                                          # not in their groups yet
    assert_equal 201, scaffold(:post, "/en/groups/#{@team.id}/add_user", { user_id: alice.id }).status
    assert_equal 200, edit(alice, { name: 'Alice' })
  end

  test 'a group admin edits group admins of the groups they administer, not of other groups' do
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)
    sign_in(@operator)
    assert_equal 200, edit(person('ada', [ @sub, VueScaffold::Membership::ADMIN ]), { name: 'Ada' })
    assert_equal 403, edit(person('eve', [ @team, VueScaffold::Membership::MEMBER ], [ @other, VueScaffold::Membership::ADMIN ]), { name: 'Eve' })
    assert_equal 200, edit(person('loner'), { name: 'Loner' }) # without groups, as before
    assert_equal 403, edit(data.admin, { name: 'Admin' })
  end

  test 'a user cannot be made a site admin by a group manager or admin' do
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)
    alice = person('alice', [ @team, VueScaffold::Membership::MEMBER ])
    sign_in(@operator)
    edit(alice, { admin: true })
    assert_not alice.reload.admin
  end
end

# A user's role: the highest role of their active memberships in active
# groups (for menus and helps open to signed-in users; see menu_access_test.rb).
class UserRoleTest < ScaffoldTestCase
  test 'the highest active role' do
    user = data.member
    assert_equal VueScaffold::Membership::MEMBER, user.role
    data[:membership].update!(role: VueScaffold::Membership::MANAGER)
    assert_equal VueScaffold::Membership::MANAGER, user.reload.role
    VueScaffold::Membership.create!(user: user, group: VueScaffold::Group.create!(name: 'Off', enabled: false), role: VueScaffold::Membership::ADMIN, enabled: true)
    assert_equal VueScaffold::Membership::MANAGER, user.reload.role # a disabled group does not count
    data[:membership].update!(enabled: false)
    assert_equal VueScaffold::Membership::MEMBER, user.reload.role
  end

  test 'menus and helps that need a role show to users with it' do
    signed_in = VueScaffold::Visibility::SIGNED_IN                          # any signed-in user: only the role decides (anywhere)
    menu = VueScaffold::Menu.create!(name: 'tools.report', label: 'Report', link: '/report', access: signed_in, role: VueScaffold::Membership::MANAGER, enabled: true)
    help = VueScaffold::Help.create!(name: 'managers', title: 'For managers', content: '<p>x</p>', access: signed_in, role: VueScaffold::Membership::MANAGER)
    user = data.member
    grant_site('help')
    assert_not menu.accessible?(user)
    assert_not help.accessible?(user)
    sign_in(user)
    titles = ->(items) { items.flat_map { |i| [ i['title'], *titles.(i['items'] || []) ] } }
    assert_not_includes titles.(scaffold(:get, '/en/helps/0/fetch').body['items']), 'For managers'
    assert_equal 403, scaffold(:get, "/en/helps/#{help.id}/fetch").status
    data[:membership].update!(role: VueScaffold::Membership::MANAGER)
    user.reload
    assert menu.accessible?(user)
    assert help.accessible?(user)
    assert_includes titles.(scaffold(:get, '/en/helps/0/fetch').body['items']), 'For managers'
    assert_equal 200, scaffold(:get, "/en/helps/#{help.id}/fetch").status
    assert VueScaffold::Help.new(role: VueScaffold::Membership::ADMIN).accessible?(data.admin) # site admins see all
  end

end
