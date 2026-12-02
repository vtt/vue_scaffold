require 'test_helper'

# config.mount_path: the gem's screens, login, downloads and page shell under
# '/admin' (the default), the site's root left to the app.
class MountPathTest < ScaffoldTestCase
  setup do
    VueScaffold.config.mount_path = '/admin'
    Rails.application.reload_routes!
    VueScaffold::Paths.reset!
  end

  teardown do
    VueScaffold.config.mount_path = '/'
    Rails.application.reload_routes!
  end

  def page(path) = (get(path, headers: { 'Accept' => 'text/html' }); response.status)

  def sign_in(user)
    post '/en/admin/sessions', params: { login: user.login, password: GemData::PASSWORD }, as: :json
    assert_response :ok
  end

  test 'the mount path is normalized' do
    { '/admin' => '/admin', 'admin/' => '/admin', '/' => '', '' => '', nil => '', '//x//y/' => '/x/y' }.each do |given, normalized|
      VueScaffold.config.mount_path = given
      assert_equal normalized, VueScaffold.config.mount_path, given.inspect
    end
  ensure
    VueScaffold.config.mount_path = '/admin'
  end

  test 'screens, the dashboard and the login are under the mount path; the rest of the site is not the gem\'s' do
    assert_equal '/en/admin/projects', Project.vs_collection_path(locale: 'en')
    assert_equal '/admin/projects/1/edit', Project.vs_member_path('edit', id: 1, locale: nil)
    assert_equal '/admin', VueScaffold::Paths.root(locale: nil)
    assert_equal '/en/admin/sessions', Rails.application.routes.url_helpers.sessions_path(locale: 'en')

    assert_equal 200, page('/en/admin/projects')
    assert_equal 200, page('/admin') # the dashboard
    assert_equal 200, page('/en/admin')
    assert_includes response.body, 'content="/en/admin/sessions"' # where the login dialog posts
    assert_equal 404, page('/en/projects')
    assert_equal 404, page('/')
    assert_nil VueScaffold::Paths.resolve('/en/projects')
    assert_nil VueScaffold::Paths.resolve('/administrators/projects')
    assert_nil VueScaffold::Paths.resolve('/admin/en/projects') # the locale comes first
  end

  test 'commands over the socket use the mounted paths, and lists and menus link to them' do
    sign_in(data.admin)
    result = scaffold(:get, '/en/admin/projects')
    assert_equal 200, result.status
    assert_equal '/en/admin/projects', result.body.dig('_scaffold_', 'config', 'route_path')
    urls = result.body.dig('_navbar_', 'start').flat_map { |m| [ m['url'], *(m['items'] || []).map { |i| i['url'] } ] }.compact
    assert urls.all? { |u| u.match?(%r{\A(/en)?/admin(/|\z)}) }, urls.inspect
    assert_equal 404, scaffold(:get, '/en/projects').status
  end

  test 'the WebSocket is mounted under the mount path, and the page tells the client where' do
    assert_equal '/admin/ws', VueScaffold.config.cable_path
    mounted = Rails.application.routes.routes.select { |r| r.app.app == ActionCable.server }.map { |r| r.path.spec.to_s }
    assert_equal [ '/admin/ws' ], mounted
    page('/admin')
    assert_includes response.body, '<meta name="vs-cable" content="/admin/ws">'
  end

  test 'the cable path can be set on its own' do
    VueScaffold.config.cable_path = 'sockets/'
    assert_equal '/sockets', VueScaffold.config.cable_path
    VueScaffold.config.mount_path = '/'
    VueScaffold.config.cable_path = nil
    assert_equal '/ws', VueScaffold.config.cable_path # at the root
  ensure
    VueScaffold.config.cable_path = nil
    VueScaffold.config.mount_path = '/admin'
  end

  test 'a menu linking vue_scaffold_root_path opens the dashboard under the mount path; a literal / stays the site\'s' do
    home = VueScaffold::Menu.new(name: 'home', link: 'vue_scaffold_root_path')
    assert_equal '/admin', home.url
    assert_equal '/de/admin', I18n.with_locale(:de) { home.url } if I18n.available_locales.include?(:de)
    assert_equal '/', VueScaffold::Menu.new(name: 'site', link: '/').url
    VueScaffold.config.mount_path = '/'
    assert_equal '/', home.url
  ensure
    VueScaffold.config.mount_path = '/admin'
  end

  test 'single sign-on comes back to sessions/authorize under the mount path' do
    request = Struct.new(:base_url).new('https://example.org')
    assert_equal 'https://example.org/admin/sessions/authorize', VueScaffold::SSO.default_redirect_uri(request)
    assert_equal({ controller: 'vue_scaffold/sessions', action: 'authorize' }, Rails.application.routes.recognize_path('/admin/sessions/authorize'))
  end

  test 'the app\'s own routes in the block are under the mount path too' do
    assert_equal({ controller: 'projects', action: 'import', locale: 'en', id: '1' },
                 Rails.application.routes.recognize_path('/en/admin/projects/1/import', method: :post))
  end
end
