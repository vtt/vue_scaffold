require 'test_helper'

# The dashboard shows the widgets the app declares, to the users allowed to
# see each one.
class DashboardTest < ScaffoldTestCase
  setup do
    @previous = VueScaffold.config.dashboard
    calls = @calls = []
    VueScaffold.config.dashboard do |d|
      d.values('Version', area: :side, admin: true) { calls << :version; { 'Release' => '1.0' } }
      d.table('Sizes', area: :right, columns: %w[Table Size]) { |user| [ [ 'users', '1 MB' ], [ 'groups', user.login ] ] }
      d.text('Broken', area: :main) { raise 'no such file' }
      d.scaffold 'Recent activity', model: 'VueScaffold::Audit', area: :main
      d.scaffold 'Settings', model: 'VueScaffold::Configuration', area: :main
      d.html('Members only', if: ->(user) { user&.login == 'member' }) { '<b>hi</b>' }
    end
  end

  teardown { VueScaffold.config.dashboard = @previous }

  def widgets = scaffold(:get, '/en').body['_dashboard_']['widgets']

  test 'admins see every widget, with its data, left then main then right' do
    sign_in(data.admin)
    list = widgets
    assert_equal %w[version broken recent_activity settings sizes], list.map { |w| w['id'] }
    assert_equal %w[left main main main right], list.map { |w| w['area'] } # :side is :left
    assert_equal({ 'Release' => '1.0' }, list[0]['data'])
    sizes = list.last
    assert_equal [ 'groups', 'admin' ], sizes['data'][1] # blocks receive the user
    assert_equal %w[Table Size], sizes['columns']
    assert_equal '/en/audits', list[2]['url']
  end

  test 'an unknown area is a configuration error' do
    error = assert_raises(ArgumentError) { VueScaffold::Dashboard.new.text('Oops', area: :top) { '' } }
    assert_match(/left, main, right/, error.message)
  end

  test 'others see only what is meant for them; admin-only data is never computed for them' do
    grant_site('dashboard')
    sign_in(data.member)
    assert_equal %w[broken recent_activity members_only sizes], widgets.map { |w| w['id'] } # no admin widget, no settings list
    assert_empty @calls
  end

  test 'a failing widget shows its error, the others still load' do
    sign_in(data.admin)
    broken = widgets.find { |w| w['id'] == 'broken' }
    assert_match(/no such file/, broken['error'])
    assert_nil broken['data']
  end

  test 'one widget can be fetched alone (refresh)' do
    sign_in(data.admin)
    result = scaffold(:get, '/en', { widget: 'version' }).body['_dashboard_']
    assert_equal 'version', result['widget']
    assert_equal [ 'version' ], result['widgets'].map { |w| w['id'] }
  end

  test 'signed in with no dashboard: their profile opened instead (never on a widget refresh); with it, no profile' do
    sign_in(data.member)
    root = scaffold(:get, '/en').body
    assert_empty root['_dashboard_']['widgets']
    assert_equal VueScaffold::User.vs_collection_path('profile', locale: :en), root['_open_']
    assert_nil scaffold(:get, '/en', { widget: 'sizes' }).body['_open_']
    grant_site('dashboard')
    assert_nil scaffold(:get, '/en').body['_open_']
  end

  test "the navbar's Sign in (the profile, login=1): a visitor gets the login dialog; once signed in, the page they're on again" do
    assert_equal 401, visit(:get, '/en/users/profile', { login: '1' }).status
    sign_in(data.member)
    assert_equal true, scaffold(:get, '/en/users/profile', { login: '1' }).body['_reload_']
    assert scaffold(:get, '/en/users/profile').body['_dialog_']                    # (the profile itself, from the user menu)
  end

  test "visitors: nothing without the Anonymous group's dashboard permission; with it, what is meant for them" do
    VueScaffold::Group.ensure_anonymous!
    assert_empty visit(:get, '/en').body['_dashboard_']['widgets']
    assert_equal 403, visit(:get, '/en', { stat: '1' }).status
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'dashboard', enabled: true)
    assert_equal %w[broken sizes], visit(:get, '/en').body['_dashboard_']['widgets'].map { |w| w['id'] } # (nothing audited they may read: no recent activity)
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'read', item_type: 'Project', enabled: true, permissible_self: true)
    list = visit(:get, '/en').body['_dashboard_']['widgets']
    assert_equal %w[broken recent_activity sizes], list.map { |w| w['id'] }   # no admin widget, no settings list, no member-only one (audits: those of what they may read)
    assert_match(/NoMethodError/, list.last['error'])                       # (a block that assumes a user: its widget shows the error)
    assert_empty @calls
  end


  test "a widget whose if: raises (written for users, given a visitor's nil) is left out; errors name their class only to non-admins" do
    VueScaffold::Group.ensure_anonymous!
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'dashboard', enabled: true)
    VueScaffold.config.dashboard { |d| d.text('Mine', if: ->(user) { user.login.present? }) { 'x' }; d.text('Broken') { raise 'SELECT secret FROM t' } }
    list = visit(:get, '/en').body['_dashboard_']['widgets']
    assert_equal %w[broken], list.map { |w| w['id'] }
    assert_equal 'RuntimeError', list.first['error']                          # (not the message: it may hold SQL)
  end

end
