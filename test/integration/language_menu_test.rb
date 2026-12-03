require 'test_helper'

# The user menu's Language entry: each enabled language by its own name, the
# current one ticked, once there are two or more (the client opens the same
# page in the one chosen: frontend/locales.js).
class LanguageMenuTest < ScaffoldTestCase
  setup { @locales = I18n.available_locales }
  teardown { I18n.available_locales = @locales }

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

  test 'a disabled language is not offered' do
    sign_in(data.admin)
    VueScaffold::Language.create!(code: 'vi', name: 'Tiếng Việt', english_name: 'Vietnamese', enabled: false)
    VueScaffold::Language.set_available_locales
    assert_nil language_menu('en')
  end
end
