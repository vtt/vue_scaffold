require 'test_helper'

# Actions an app's scaffold controller serves on HTTP (VueScaffold::Controller)
# answer JSON requests only, except the downloads the model declares (a link
# a browser opens); every one is authorized whatever the request's format,
# so a forged Accept header changes nothing. From the final security audit
# (A4).
class HttpActionsTest < ScaffoldTestCase
  def upload = Rack::Test::UploadedFile.new(Tempfile.new([ 'names', '.txt' ]).tap { |f| f.write("Forged\n"); f.close }.path, 'text/plain')

  test "a request that isn't JSON is refused before the action runs, whoever sends it" do
    sign_in(data.admin)
    post "/en/projects/#{data[:project].id}/import", params: { files: [ upload ] }, headers: { 'Accept' => 'text/html' }
    assert_response :not_acceptable
    assert_not Task.exists?(name: 'Forged')
    post "/en/projects/#{data[:project].id}/import", params: { files: [ upload ] }, headers: { 'Accept' => 'application/json' }
    assert_response :ok                                                             # (JSON: as the client sends it)
    assert Task.exists?(name: 'Forged')
  end

  test 'a declared download opens in the browser, authorized as any request' do
    sign_in(data.member)
    get "/en/projects/#{data[:project].id}/brief", headers: { 'Accept' => 'text/html' }
    assert_response :ok
    assert_equal 'Brief: Apollo', response.body
    get "/en/projects/#{data[:other_project].id}/brief", headers: { 'Accept' => 'text/html' }
    assert_response :forbidden                                                      # not theirs: refused, as over JSON
    reset!
    get "/en/projects/#{data[:project].id}/brief", headers: { 'Accept' => 'text/html' }
    assert_response :unauthorized                                                   # a visitor: Anonymous holds nothing
  end

  test 'an HTTP action naming no rule is for site admins only' do
    sign_in(data.member)
    get "/en/projects/#{data[:project].id}/raw", headers: { 'Accept' => 'text/html' }
    assert_response :forbidden
    reset!
    sign_in(data.admin)
    get "/en/projects/#{data[:project].id}/raw", headers: { 'Accept' => 'text/html' }
    assert_response :ok
  end

  test "the gem's own pages still open in the browser: the page shell, the sign-in steps, the translations file" do
    get '/en/projects', headers: { 'Accept' => 'text/html' }
    assert_response :ok
    sign_in(data.admin)
    get '/en/translations/download', headers: { 'Accept' => 'text/html' }
    assert_response :ok
    assert_match(/\Aen:|^---/, response.body)
  end

  test "the app's own pages (plain MVC, not a scaffold controller) are untouched, in any format" do
    get '/home', headers: { 'Accept' => 'text/html' }
    assert_response :ok
    assert_equal 'home ', response.body
    sign_in(data.member)
    get '/secret', headers: { 'Accept' => 'text/html' }
    assert_equal "secret #{data.member.login}", response.body
    get '/secret', headers: { 'Accept' => 'application/json' }
    assert_equal data.member.login, response.parsed_body['login']
  end

  test "a routed action the model doesn't declare answers 404 to anyone, as over the socket" do
    original = Project.method(:vs_download_actions)
    Project.define_singleton_method(:vs_download_actions) { %w[brief] }         # projects#raw still routed, no longer declared
    secret = data[:other_project]
    get "/en/projects/#{secret.id}/raw", headers: { 'Accept' => 'application/json' }
    assert_response :not_found
    assert_not_includes response.body, secret.name
    sign_in(data.admin)
    get "/en/projects/#{secret.id}/raw", headers: { 'Accept' => 'application/json' }
    assert_response :not_found
  ensure
    Project.define_singleton_method(:vs_download_actions, original)
  end
end
