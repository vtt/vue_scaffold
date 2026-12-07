require 'test_helper'

# config.login_path: the sign-in pages at the app's own path (/login, not
# /admin/login), their route names unchanged so every link and redirect
# follows; sign-out, the JSON endpoints and the single sign-on return
# address stay under the mount path.
class LoginPathTest < ScaffoldTestCase
  def with_login_path(path)
    VueScaffold.config.login_path = path
    Rails.application.reload_routes!
    yield
  ensure
    VueScaffold.config.login_path = nil
    Rails.application.reload_routes!
  end

  def urls = Rails.application.routes.url_helpers

  def mount = VueScaffold.config.mount_path # (the dummy app's: the site's root)

  test 'the pages at /sign-in: not signed in goes there, a sign-in comes back; each step there; sign-out and the JSON sign-in where they were' do
    with_login_path('/sign-in/') do
      assert_equal '/en/sign-in', urls.vue_scaffold_login_path(locale: 'en')
      assert_equal '/en/sign-in/code', urls.vue_scaffold_login_code_path(locale: 'en')
      assert_equal '/en/sign-in/remember', urls.vue_scaffold_login_remember_path(locale: 'en')
      assert_equal "/en#{mount}/logout", urls.vue_scaffold_logout_path(locale: 'en')
      assert_equal "/en#{mount}/sessions", urls.sessions_path(locale: 'en')
      get '/secret'
      assert_redirected_to '/en/sign-in'
      follow_redirect!
      assert_response :ok
      assert_select 'form[action="/en/sign-in"]'
      post '/en/sign-in', params: { login: data.member.login, password: GemData::PASSWORD }
      assert_redirected_to '/secret'
      get '/en/sign-in/reset'
      assert_response :ok
      get "/en#{mount}/login" # (not there any more)
      assert_response :not_found
      post "/en#{mount}/logout"
      assert_response :see_other
      post "/en#{mount}/sessions", params: { login: data.member.login, password: GemData::PASSWORD }, as: :json
      assert_response :ok
    end
  end

  test 'not a path of the site: refused when the routes are drawn' do
    assert_raises(ArgumentError) { with_login_path('https://evil.example/login') {} }
    assert_raises(ArgumentError) { with_login_path('login') {} }
  end
end
