require 'test_helper'

# Who sees a menu entry or a help page (VueScaffold::Visibility): a
# convenience, never a guard. An entry opening a model shows as the model
# allows, or by grants on the entry; others by their access level (0 granted
# only, 1 signed-in users, 2 everyone) or by grants. A role counts among the
# groups that give the read; at access 1 or 2, anywhere.
class MenuAccessTest < ScaffoldTestCase
  MANAGER = VueScaffold::Membership::MANAGER
  V = VueScaffold::Visibility

  def menu(link, **attributes) = VueScaffold::Menu.create!({ name: "test.#{SecureRandom.hex(4)}", label: 'Entry', link: link, enabled: true }.merge(attributes))
  def anonymous_grant(item) = VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'read', item: item, permissible_self: true, enabled: true)
  def manager_elsewhere(user) = VueScaffold::Membership.create!(user: user, group: VueScaffold::Group.create!(name: "Side #{SecureRandom.hex(3)}", enabled: true), role: MANAGER, enabled: true)

  setup { VueScaffold::Group.ensure_anonymous! }

  test "a model's entry with a role: the role in a group that may read the model, not anywhere" do
    entry = menu('Project', role: MANAGER)
    member = data.member                                                       # reads Apollo, a member of that team
    assert menu('Project').accessible?(member)                                 # (no role: as the model allows)
    assert_not entry.accessible?(member)
    manager_elsewhere(member)                                                  # a manager of a group that reads no projects
    assert_not entry.accessible?(member.reload)
    data[:membership].update!(role: MANAGER)                                   # a manager in the team that reads Apollo
    assert entry.accessible?(member.reload)
  end

  test "a role is never Anonymous's: its grants carry none" do
    anonymous_grant(data[:other_project])                                      # Anonymous may read a project
    outsider = user('outsider')
    manager_elsewhere(outsider)
    assert menu('Project').accessible?(outsider.reload)
    assert menu('Project').accessible?(nil)                                    # visitors too
    assert_not menu('Project', role: MANAGER).accessible?(outsider)
    assert_not menu('Project', role: MANAGER).accessible?(nil)
  end

  test "a model's entry also shows by grants on it (the model's rules still decide the screen)" do
    outsider = user('outsider')
    group = VueScaffold::Group.create!(name: 'Readers', enabled: true)
    VueScaffold::Membership.create!(user: outsider, group: group, enabled: true)
    entry = menu('Project')
    assert_not entry.accessible?(outsider.reload)
    group.permissions.create!(name: 'read', item: entry, permissible_self: true, enabled: true)
    assert entry.accessible?(outsider.reload)
    assert_not Project.authorized_for?(outsider)                               # (the list itself: still refused)
    entry.update!(role: MANAGER)
    assert_not entry.accessible?(outsider.reload)                              # granted, but not by a group they manage
  end

  test "another link: by its access level; 0 is granted only (site admins with no grants)" do
    member = data.member
    closed = menu('/report')
    assert_equal V::GRANTED, closed.access
    assert [ closed.accessible?(data.admin), closed.accessible?(member), closed.accessible?(nil) ] == [ true, false, false ]
    signed_in = menu('/report', access: V::SIGNED_IN)
    assert [ signed_in.accessible?(member), signed_in.accessible?(nil) ] == [ true, false ]
    everyone = menu('/report', access: V::EVERYONE)
    assert [ everyone.accessible?(member), everyone.accessible?(nil) ] == [ true, true ]
    everyone.update!(role: MANAGER)
    assert [ everyone.accessible?(member), everyone.accessible?(nil) ] == [ false, false ] # visitors have no role
    manager_elsewhere(member)
    assert everyone.accessible?(member.reload)                                 # at 1 or 2: the role anywhere
  end

  test 'another link by grants: from groups holding the role; Anonymous for visitors' do
    member = data.member
    entry = menu('/report')
    data[:group].permissions.create!(name: 'read', item: entry, permissible_self: true, enabled: true)
    assert entry.accessible?(member.reload)
    entry.update!(role: MANAGER)
    manager_elsewhere(member)
    assert_not entry.accessible?(member.reload)                                # the granting team: a member there
    data[:membership].update!(role: MANAGER)
    assert entry.accessible?(member.reload)
    open = menu('/news')
    anonymous_grant(open)
    assert open.accessible?(nil)
    assert open.accessible?(user('outsider'))
  end

  test 'an admin simulating a user sees their menus' do
    entry = menu('/report', access: V::SIGNED_IN, role: MANAGER)
    admin = data.admin
    def admin.simulated_user = @simulating
    admin.instance_variable_set(:@simulating, data.member)
    assert_not entry.accessible?(admin)
    data[:membership].update!(role: MANAGER)
    admin.instance_variable_set(:@simulating, data.member.reload)
    assert entry.accessible?(admin)
  end

  test 'help pages: the same levels, roles and grants; visitors with the help permission granted to Anonymous' do
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'help', enabled: true) # (site-wide: Help itself)
    VueScaffold::Help.create!(name: 'home', title: 'Help', content: '<p>Home</p>', access: V::EVERYONE)
    open = VueScaffold::Help.create!(name: 'faq', title: 'FAQ', content: '<p>q</p>', access: V::EVERYONE)
    staff = VueScaffold::Help.create!(name: 'staff', title: 'Staff', content: '<p>s</p>', access: V::SIGNED_IN)
    hidden = VueScaffold::Help.create!(name: 'internal', title: 'Internal', content: '<p>i</p>')
    assert [ open.accessible?(nil), staff.accessible?(nil), hidden.accessible?(nil) ] == [ true, false, false ]
    assert [ staff.accessible?(data.member), hidden.accessible?(data.member) ] == [ true, false ]
    result = visit(:get, '/en/helps/0/fetch')
    assert_equal 200, result.status, result.body.inspect[0, 300]
    titles = result.body['items'].map { |i| i['title'] }
    assert_equal [ 'FAQ' ], titles
    assert_equal 200, visit(:get, "/en/helps/#{open.id}/fetch").status
    assert_not_equal 200, visit(:get, "/en/helps/#{staff.id}/fetch").status
    data[:group].permissions.create!(name: 'read', item: hidden, permissible_self: true, enabled: true)
    assert hidden.accessible?(data.member.reload)
  end

  test 'code and seeds name access levels by symbol' do
    assert_equal [ 0, 1, 2, 2 ], [ :granted, :signed_in, :everyone, '2' ].map { |v| V.level(v) }
    assert_raises(ArgumentError) { V.level(:public) }
  end
end
