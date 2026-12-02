require 'test_helper'

# Nobody signed in (never logged in, logged out, or the session expired):
# every refusal answers 401, which opens the client's login dialog. 403 is
# only for a signed-in user who may not do something.
class NotSignedInTest < ScaffoldTestCase
  def upload(path)
    file = Tempfile.new([ 'upload', '.json' ])
    file.write('{}')
    file.close
    post path, params: { files: [ Rack::Test::UploadedFile.new(file.path, 'application/json') ] }, headers: { 'Accept' => 'application/json' }
  ensure
    file&.unlink
  end

  def assert_login_required
    get '/en/projects/serialize_all'
    assert_response :unauthorized
    get "/en/projects/#{data[:project].id}/serialize"
    assert_response :unauthorized
    upload('/en/projects/deserialize')
    assert_response :unauthorized
    get '/en/translations/download', headers: { 'Accept' => 'text/html' }
    assert_response :unauthorized
    upload("/en/projects/#{data[:project].id}/import") # the app's own HTTP action
    assert_response :unauthorized
    assert_equal 401, scaffold(:get, '/en/projects').status
    assert_equal 401, scaffold(:get, '/en/configurations').status
  end

  test 'never signed in: 401 everywhere' do
    assert_login_required
  end

  test 'logged out: 401' do
    sign_in(data.member)
    assert_equal 403, scaffold(:get, '/en/configurations').status # signed in, not allowed
    delete '/en/sessions/0', headers: { 'Accept' => 'application/json' }
    assert_login_required
  end

  test 'session expired: 401' do
    sign_in(data.member)
    assert_equal 403, scaffold(:get, '/en/configurations').status
    travel VueScaffold::Security.timeout + 1.minute
    get '/en/projects/serialize_all'
    assert_response :unauthorized
    assert_equal 401, scaffold(:get, '/en/projects').status
  end
end
