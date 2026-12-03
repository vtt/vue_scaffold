require 'test_helper'

# Site-wide permissions, dashboard and help: given to a group with no model
# or record. Without them, no dashboard widgets (nor the status report) and
# no help; site admins hold both.
class SitePermissionsTest < ScaffoldTestCase
  def widgets = scaffold(:get, '/en').body.dig('_dashboard_', 'widgets')
  def navbar_help = scaffold(:get, '/en/projects').body.dig('_navbar_', 'help')

  setup do
    @dashboard = VueScaffold.config.dashboard
    VueScaffold.config.dashboard { |d| d.text('Hello') { |user| 'hi' } }
    VueScaffold::Help.create!(name: 'home', title: 'Welcome', content: '<p>Hello</p>')
  end
  teardown { VueScaffold.config.instance_variable_set(:@dashboard, @dashboard) }

  test 'a site-wide permission has no model or record, and grants itself' do
    permission = data[:group].permissions.create!(name: 'dashboard', item_type: 'Project', item_id: data[:project].id, permissible_self: false, permissible_descendants: true)
    assert_equal [ nil, nil, true, false ], permission.values_at(:item_type, :item_id, :permissible_self, :permissible_descendants)
    assert_includes VueScaffold::Models::Permission.names, 'help'
    other = data[:group].permissions.build(name: 'read')
    assert_not other.valid? # every other permission names a model
  end

  test 'without the dashboard permission: no widgets, no status report; with it: the dashboard' do
    sign_in(data.member)
    assert_empty widgets
    assert_equal 403, scaffold(:get, '/en', { stat: '1' }).status
    grant_site('dashboard')
    assert_equal [ 'hello' ], widgets.map { |w| w['id'] }
  end

  test 'without the help permission: no Help button and no help pages; with it: both' do
    sign_in(data.member)
    assert_equal false, navbar_help
    assert_equal 403, scaffold(:get, '/en/helps/0/fetch').status
    grant_site('help')
    assert_equal true, navbar_help
    assert_equal 200, scaffold(:get, '/en/helps/0/fetch').status
  end

  test 'site admins hold both; an immutable user only when its group is granted them' do
    sign_in(data.admin)
    assert_equal [ 'hello' ], widgets.map { |w| w['id'] }
    assert_equal true, navbar_help
    kiosk = user('kiosk', immutable: true)
    VueScaffold::Membership.create!(user: kiosk, group: data[:group], enabled: true)
    assert_not kiosk.site_permission?('dashboard')
    grant_site('dashboard')
    assert kiosk.reload.site_permission?('dashboard')
  end

  test 'a group admin gives a child group only what its own group holds' do
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)
    child = VueScaffold::Group.create!(name: 'Child', parent: data[:group], enabled: true)
    bump(data.member)
    sign_in(data.member)
    assert_equal 406, scaffold(:post, '/en/permissions', { group_id: child.id, name: 'help', enabled: true }).status # the team doesn't hold help
    grant_site('help')
    assert_equal 201, scaffold(:post, '/en/permissions', { group_id: child.id, name: 'help', enabled: true }).status
  end
end
