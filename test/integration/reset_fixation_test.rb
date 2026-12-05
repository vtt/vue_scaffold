require 'test_helper'

# A reset's checked token goes in a new session: whoever planted the old
# session id in the victim's browser can't finish the reset with it.
class ResetFixationTest < ScaffoldTestCase
  def user = data.member

  test 'the session id changes once the emailed token is checked; the old id finishes nothing' do
    get '/en/login/reset'
    planted = cookies[VueScaffold::Cable.session_key]
    post '/en/login/reset', params: { login: user.login, email: user.email }
    post '/en/login/password', params: { reset_password_token: user.reload.tokens['reset'] }
    assert_not_equal planted, cookies[VueScaffold::Cable.session_key]
    attacker = open_session
    attacker.cookies[VueScaffold::Cable.session_key] = planted
    attacker.post '/en/login/password', params: { password: 'attacker-pass-123', password_confirmation: 'attacker-pass-123' }
    assert_not user.reload.authenticate('attacker-pass-123')
    post '/en/login/password', params: { password: 'victim-pass-1234', password_confirmation: 'victim-pass-1234' } # the victim goes on
    assert user.reload.authenticate('victim-pass-1234')
  end
end
