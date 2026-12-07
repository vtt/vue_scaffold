require 'test_helper'

# Over HTTP only the page shell, file transfers and login/logout remain; the
# scaffold itself runs over the WebSocket.
class HttpEndpointsTest < ScaffoldTestCase
  test 'scaffold JSON is not served over HTTP' do
    sign_in(data.admin)
    project = data[:project]
    get '/en/projects', headers: { 'Accept' => 'application/json' }
    assert_response :not_found
    get "/en/projects/#{project.id}/edit", headers: { 'Accept' => 'application/json' }
    assert_response :not_found
    put "/en/projects/#{project.id}", params: { budget: 1 }, as: :json
    assert_response :not_found
    assert_not_equal 1, project.reload.budget
    get '/en', headers: { 'Accept' => 'application/json' } # the dashboard is on the socket
    assert_response :no_content
  end

  test 'scaffold URLs load the page shell with login endpoints' do
    get '/en/projects'
    assert_response :ok
    assert_select 'meta[name=?][content=?]', 'vs-session-url', '/en/sessions'
    assert_select 'meta[name=?][content=?]', 'vs-session-reset-password', '/en/sessions/reset_password'
    assert_select 'meta[name=?]', 'vs-session-sso'
    get '/'
    assert_response :ok
  end

  test 'login, logout and downloads stay on HTTP' do
    sign_in(data.admin)
    get '/en/translations/download'
    assert_response :ok
    other = VueScaffold::Session.unscoped.create!(session_id: 'other-session', data: {})
    delete "/en/sessions/#{other.id}", headers: { 'Accept' => 'application/json' } # ending another session: socket only
    assert_response :not_found
    assert VueScaffold::Session.unscoped.exists?(other.id)
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json' }
    assert_response :ok
    assert JSON.parse(response.body)['_logout_']
  end

  test 'logging out of a simulated session returns to your own session' do
    sign_in(data.admin)
    assert_equal 200, scaffold(:get, "/en/users/#{data.member.id}/simulate").status
    assert_equal 403, scaffold(:get, '/en/configurations').status # now acting as the member
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json' }
    assert_response :ok
    assert JSON.parse(response.body)['_reload_']
    assert_nil JSON.parse(response.body)['_logout_']
    assert_equal 200, scaffold(:get, '/en/configurations').status # back to the admin, still logged in
  end

  test 'the translations download is for admins only' do
    sign_in(data.member)
    get '/en/translations/download'
    assert_response :forbidden
    as(data.admin)
    get '/en/translations/download'
    assert_response :ok
    assert_match(/^:?en:$/, response.body)
  end

  test "simulating a user: the gem's screens act as them; an app's own pages as the admin, unless they opt in (vs_simulation)" do
    sign_in(data.admin)
    assert_equal 200, scaffold(:get, "/en/users/#{data.member.id}/simulate").status
    get '/whoami'
    assert_equal data.admin.login, response.body
    get '/whoami/simulating'
    assert_equal data.member.login, response.body
  end
end

