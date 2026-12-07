require 'test_helper'

# Color themes: the site's (site_theme setting) and each user's own, chosen
# in the navbar's user menu and kept in their preferences.
class ThemesTest < ScaffoldTestCase
  setup { @themes = VueScaffold.config.themes }
  teardown { VueScaffold.config.themes = @themes }

  test 'the gem comes with seven themes, each styled (clean in its own stylesheet, imported)' do
    assert_equal %w[blue gold graphite forest burgundy dark clean], VueScaffold.config.themes
    dir = File.expand_path('../../frontend/stylesheets', __dir__)
    css = File.read("#{dir}/scaffold.scss")
    assert_includes css, "@import 'clean';"
    css += File.read("#{dir}/_clean.scss")
    (VueScaffold.config.themes - %w[blue]).each { |name| assert_includes css, %([data-vs-theme="#{name}"]), name } # blue: the defaults
  end

  def page_theme
    get '/en/projects', headers: { 'Accept' => 'text/html' }
    response.body[/<html data-vs-theme="([^"]*)"/, 1]
  end

  def choose(name) = scaffold(:get, '/en/users/theme', { name: name })

  def theme_menu(result)
    profile = result.body.dig('_navbar_', 'start').last
    profile['items'].find { |i| i['icon'] == 'fa-palette' }
  end

  test 'the site theme is a setting, blue by default, sent to the browser' do
    assert_equal [ 'blue', 'string' ], VueScaffold::Configuration.unscoped.where(name: 'site_theme').pick(:value, :category)
    assert_equal 'blue', VueScaffold::Models::Configuration.client_settings['site_theme']
    VueScaffold::Configuration.unscoped.find_by!(name: 'site_theme').update!(value: 'gold')
    VueScaffold.config.cache.clear
    assert_equal 'gold', VueScaffold.site_theme
    VueScaffold::Configuration.unscoped.find_by!(name: 'site_theme').update!(value: 'purple') # not a theme: the first one
    assert_equal 'blue', VueScaffold.site_theme
  end

  test "the page's <html> carries the theme: the user's own, else the site's" do
    assert_equal 'blue', page_theme # a visitor
    sign_in(data.member)
    assert_equal 'blue', page_theme
    choose('gold')
    assert_equal 'gold', page_theme
  end

  test 'a user chooses a theme, kept in their preferences without an audit entry' do
    sign_in(data.member)
    entries = VueScaffold::Audit.unscoped.where(item_type: 'VueScaffold::User', item_id: data.member.id).count
    lock = data.member.reload.lock_version # (signing in wrote the user)
    result = choose('gold')
    assert_equal 200, result.status
    assert_equal({ 'user' => 'gold', 'site' => 'blue' }, result.body['_theme_'])
    assert_equal 'gold', data.member.reload.data.dig('preferences', 'theme')
    assert_equal [ entries, lock ], [ VueScaffold::Audit.unscoped.where(item_type: 'VueScaffold::User', item_id: data.member.id).count, data.member.lock_version ]
    assert_equal({ 'user' => nil, 'site' => 'blue' }, choose('').body['_theme_']) # back to the site's
    assert_nil data.member.reload.data.dig('preferences', 'theme')
    assert_equal 400, choose('purple').status
  end

  test 'visitors have no theme of their own' do
    assert_equal 401, visit(:get, '/en/users/theme', { name: 'gold' }).status
  end

  test "the user menu's Theme entry lists the site default and each theme" do
    VueScaffold.config.themes = %w[blue gold teal] # an app's own theme
    sign_in(data.member)
    result = scaffold(:get, '/en/projects')
    menu = theme_menu(result)
    assert_equal [ '', 'blue', 'gold', 'teal' ], menu['items'].map { |i| i['theme'] }
    assert_equal [ 'Site default', 'Blue', 'Gold', 'Teal' ], menu['items'].map { |i| i['label'] }
    assert_equal '/en/users/theme?name=gold', menu['items'][2]['url']
    assert_equal({ 'user' => nil, 'site' => 'blue' }, result.body.dig('_navbar_', 'theme'))
  end

  test 'while simulating a user, the theme stays the signed-in admin\'s' do
    sign_in(data.admin)
    assert_equal 200, scaffold(:get, "/en/users/#{data.member.id}/simulate").status
    assert_equal 'gold', choose('gold').body.dig('_theme_', 'user')
    assert_equal 'gold', data.admin.reload.data.dig('preferences', 'theme')
    assert_nil data.member.reload.data.dig('preferences', 'theme')
  end
end
