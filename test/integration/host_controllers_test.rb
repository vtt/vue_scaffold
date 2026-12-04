require 'test_helper'

# An app's own controllers on ApplicationController (RequestContext): what
# they write is judged as the person signed in, or, with an API token, as the
# token's user, never as a visitor or as the session's person.
class HostControllersTest < ScaffoldTestCase
  def token_for(user) = SecureRandom.alphanumeric(50).tap { |t| user.reload.tokens['api'] = t; user.save!(validate: false) }

  test 'a write in an action that never asks for current_user is judged as the person signed in' do
    sign_in(data.admin)
    put "/host/projects/#{data[:project].id}", params: { name: 'Apollo II' }
    assert_response :ok                                   # (before: judged as a visitor, refused)
    assert_equal 'Apollo II', data[:project].reload.name
    as(data.member)                                       # who may not update the project itself
    put "/host/projects/#{data[:project].id}", params: { name: 'Mine' }
    assert_response :forbidden
  end

  test 'an API request on ApplicationController runs as the token’s user, not the session’s' do
    put "/host/api/projects/#{data[:project].id}", params: { name: 'By the API' }, headers: { 'Token-Login' => data.admin.login, 'Token-Key' => token_for(data.admin) }
    assert_response :ok                                   # (before: judged as a visitor, refused)
    sign_in(data.admin)                                   # an admin's session cookie along with a member's token
    put "/host/api/projects/#{data[:project].id}", params: { name: 'Mine' }, headers: { 'Token-Login' => data.member.login, 'Token-Key' => token_for(data.member) }
    assert_response :forbidden                            # the member's write, not the admin's
    assert_equal 'By the API', data[:project].reload.name
  end
end
