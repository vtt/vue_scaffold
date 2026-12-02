require 'test_helper'

# State-changing HTTP requests must come from this site (Origin header or
# Sec-Fetch-Site), instead of carrying a CSRF token.
class OriginCheckTest < ScaffoldTestCase
  setup { ActionController::Base.allow_forgery_protection = true }
  teardown { ActionController::Base.allow_forgery_protection = false }

  def login(headers)
    post '/en/sessions', params: { login: data.admin.login, password: GemData::PASSWORD }, as: :json, headers: headers
  end

  test 'requests from this site are accepted without a token' do
    login('Origin' => 'http://www.example.com')
    assert_response :ok
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json', 'Sec-Fetch-Site' => 'same-origin' }
    assert_response :ok
  end

  test 'requests from another site are refused' do
    login('Origin' => 'https://evil.example.org')
    assert_response :forbidden
    login('Origin' => 'null')
    assert_response :forbidden
    login('Sec-Fetch-Site' => 'cross-site')
    assert_response :forbidden
    login({}) # neither header: not a browser page of this site
    assert_response :forbidden
  end

  test 'a cross-site logout does not end the session' do
    login('Origin' => 'http://www.example.com')
    assert_response :ok
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json', 'Origin' => 'https://evil.example.org' }
    assert_response :forbidden
    assert_equal 200, scaffold(:get, '/en/projects').status
  end

  test 'configured origins are accepted; reads are never checked' do
    VueScaffold.config.allowed_origins = [ 'https://admin.example.net' ]
    login('Origin' => 'https://admin.example.net')
    assert_response :ok
    get '/en/projects', headers: { 'Origin' => 'https://evil.example.org' }
    assert_response :ok
  ensure
    VueScaffold.config.allowed_origins = []
  end
end
