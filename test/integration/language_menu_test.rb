require 'test_helper'

# The user menu's Language entry: each enabled language by its own name, the
# current one ticked, once there are two or more (the client opens the same
# page in the one chosen: frontend/locales.js).
class LanguageMenuTest < ScaffoldTestCase
  setup { @locales = I18n.available_locales }
  teardown do
    I18n.available_locales = @locales
    I18n.locale = I18n.default_locale # (a request in a language now gone leaves it set: never for the next test)
  end

  def language_menu(locale)
    VueScaffold.config.cache.clear
    profile = scaffold(:get, "/#{locale}/projects").body.dig('_navbar_', 'start').last
    profile['items'].find { |i| i['icon'] == 'fa-language' }
  end

  test 'none with one language; with two, both by their own names, the current one ticked' do
    sign_in(data.admin)
    assert_nil language_menu('en')
    VueScaffold::Language.create!(code: 'vi', name: 'Tiếng Việt', english_name: 'Vietnamese', enabled: true)
    VueScaffold::Language.set_available_locales
    menu = language_menu('vi')
    assert_equal 'Ngôn ngữ', menu['label']
    assert_equal [ [ 'English', 'en', 'fa-circle' ], [ 'Tiếng Việt', 'vi', 'fa-check' ] ], menu['items'].map { |i| i.values_at('label', 'locale', 'icon') }
    assert_equal %w[en vi], menu['items'].first['locales'].sort
    assert_equal 'fa-check', language_menu('en')['items'].find { |i| i['locale'] == 'en' }['icon']
  end

  test "a language chosen is kept in the user's preferences: pages without one in their path open in it" do
    VueScaffold::Language.create!(code: 'vi', name: 'Tiếng Việt', english_name: 'Vietnamese', enabled: true)
    VueScaffold::Language.set_available_locales
    sign_in(data.admin)
    item = language_menu('en')['items'].find { |i| i['locale'] == 'vi' }
    assert_equal '/en/users/language?code=vi', item['url']
    assert_equal 200, scaffold(:get, '/en/users/language', { code: 'vi' }).status # (the client sends the url's query as params)
    assert_equal 'vi', data.admin.reload.data.dig('preferences', 'locale')
    get '/projects', headers: { 'Accept' => 'text/html', 'Accept-Language' => 'en' } # no locale in the path: theirs, not the browser's
    assert_redirected_to '/vi/projects'
    get '/en/projects', headers: { 'Accept' => 'text/html' } # one in the path wins
    assert_response :ok
    assert_equal 400, scaffold(:get, '/en/users/language', { code: 'xx' }).status # not a language here
    reset!
    get '/projects', headers: { 'Accept' => 'text/html', 'Accept-Language' => 'en' } # a visitor: the browser's
    assert_response :ok
  end

  test "the navigation menu is in the page's language" do
    VueScaffold::Language.create!(code: 'vi', name: 'Tiếng Việt', english_name: 'Vietnamese', enabled: true)
    VueScaffold::Language.set_available_locales
    VueScaffold::Menus.sync! # (keys declared since the menus were made)
    sign_in(data.admin)
    labels = ->(locale) do
      VueScaffold.config.cache.clear
      walk = ->(items) { items.flat_map { |i| [ i['label'] ] + walk.(i['items'] || []) } }
      walk.(scaffold(:get, "/#{locale}/projects").body.dig('_navbar_', 'start'))
    end
    vi = labels.('vi')
    assert_includes vi, 'Bảo mật'
    assert_includes vi, 'Bảo trì'
    assert_includes vi, 'Người dùng'
    assert_includes vi, 'Tải xuống tệp YAML'
    en = labels.('en')
    assert_includes en, 'Security'
    assert_includes en, 'Users'
    assert_includes en, 'Download YAML file'
  end

  test 'a disabled language is not offered' do
    sign_in(data.admin)
    VueScaffold::Language.create!(code: 'vi', name: 'Tiếng Việt', english_name: 'Vietnamese', enabled: false)
    VueScaffold::Language.set_available_locales
    assert_nil language_menu('en')
  end

  test 'a page with no locale in its path (vs_locale_in_path false): in the language chosen, never redirected' do
    VueScaffold::Language.create!(code: 'vi', name: 'Tiếng Việt', english_name: 'Vietnamese', enabled: true)
    VueScaffold::Language.set_available_locales
    get '/app', headers: { 'Accept-Language' => 'vi' }
    assert_equal [ 200, 'app vi' ], [ response.status, response.body ] # (the browser's)
    get '/app', headers: { 'Accept-Language' => 'fr' }
    assert_equal 'app en', response.body # (none available: the default)
    get '/home', headers: { 'Accept-Language' => 'vi' }
    assert_response :found # (an ordinary page: to /vi/home)
    sign_in(data.member)
    VueScaffold.keep_user_choice(data.member, 'locale', 'vi') # (its copy older than the sign-in's write: kept all the same)
    get '/app', headers: { 'Accept-Language' => 'en' }
    assert_equal [ 200, 'app vi' ], [ response.status, response.body ] # (the user's own)
    VueScaffold.keep_user_choice(data.member, 'locale', '')
    assert_nil data.member.reload.data.dig('preferences', 'locale')
  end
end
