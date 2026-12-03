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
      d.html('Members only', if: ->(user) { user.login == 'member' }) { '<b>hi</b>' }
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
end
