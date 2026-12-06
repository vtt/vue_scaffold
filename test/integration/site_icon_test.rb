require 'test_helper'

# The site's icon: the site_icon setting, else config.favicon; on the sign-in
# pages (vs_favicon_tags) and sent to the client (vs-settings), which swaps
# the tab icon as the setting changes.
class SiteIconTest < ScaffoldTestCase
  setup { @favicon = VueScaffold.config.favicon }
  teardown { VueScaffold.config.favicon = @favicon }

  def setting = VueScaffold::Configuration.unscoped.find_by!(name: 'site_icon')

  def set(value)
    setting.update_columns(value: value) # (stored as is: what validation would refuse, too)
    VueScaffold.config.cache.clear
  end

  def login_icons
    get '/en/login'
    css_select('head link[rel=icon], head link[rel=apple-touch-icon]').map { |l| [ l['rel'], l['href'] ] }
  end

  test 'none by default: no icon tags (browsers ask for /favicon.ico), an empty client setting' do
    assert_equal [ '', 'string' ], VueScaffold::Configuration.unscoped.where(name: 'site_icon').pick(:value, :category)
    assert_nil VueScaffold.site_icon
    assert_empty login_icons
    assert_equal '', VueScaffold::Models::Configuration.client_settings['site_icon']
  end

  test "config.favicon is the default; the setting overrides it, on the sign-in pages and in the client's settings" do
    VueScaffold.config.favicon = '/images/app.png'
    assert_equal [ %w[icon /images/app.png], %w[apple-touch-icon /images/app.png] ], login_icons
    set('https://cdn.example.org/brand.svg')
    assert_equal [ %w[icon https://cdn.example.org/brand.svg], %w[apple-touch-icon https://cdn.example.org/brand.svg] ], login_icons
    get '/en/projects', headers: { 'Accept' => 'text/html' }
    assert_equal 'https://cdn.example.org/brand.svg', JSON.parse(css_select('meta[name=vs-settings]').first['content'])['site_icon']
  end

  test 'only a path on this site or an http(s) address is accepted; a stored bad one is ignored' do
    [ '/icon.png', 'https://cdn.example.org/i.png', 'http://example.org/i.ico', '' ].each do |good|
      assert setting.tap { |s| s.value = good }.valid?, good
    end
    [ 'javascript:alert(1)', '//evil.example/x.png', '/\\evil.example/x.png', 'icon.png', 'data:image/svg+xml,<svg/>', '/a b.png' ].each do |bad|
      record = setting.tap { |s| s.value = bad }
      assert_not record.valid?, bad
      assert_includes record.errors[:value], I18n.t('configuration.errors.icon_url'), bad
    end
    VueScaffold.config.favicon = '/images/app.png'
    set('javascript:alert(1)')
    assert_equal '/images/app.png', VueScaffold.site_icon
  end
end
