require 'test_helper'

# Signing in tells nobody which logins exist, by the lockout either; a new
# password signs the user out elsewhere. From the final security audit
# (section D).
class AccountProtectionTest < ScaffoldTestCase
  def attempt(login) = (post('/en/sessions', params: { login: login, password: 'wrong-guess' }, as: :json); response.status)

  test 'an unknown login locks out like a real one: the answers are the same, attempt after attempt' do
    real = user('real-person')
    tries = VueScaffold::Security.lockout_attempts + 2
    real_answers = Array.new(tries) { attempt(real.login) }
    unknown_answers = Array.new(tries) { attempt('nobody-at-all') }
    assert_equal real_answers, unknown_answers
    assert_includes real_answers, 423                                          # (both locked in the end)
    travel VueScaffold::Security.lockout_expiry + 1.second do                  # after the lock: one more failure locks either again
      assert_equal [ attempt(real.login), attempt(real.login) ], [ attempt('nobody-at-all'), attempt('nobody-at-all') ]
    end
  end

  def session_rows(user) = ActiveRecord::SessionStore::Session.where("data->>'user_id' = ?", user.id.to_s)

  test 'changing their own password signs the user out everywhere else; this session stays' do
    member = data.member
    other = open_session
    other.post '/en/sessions', params: { login: member.login, password: GemData::PASSWORD }, as: :json
    sign_in(member)
    assert_equal 2, session_rows(member).count
    result = scaffold(:put, "/en/users/#{member.id}", { current_password: GemData::PASSWORD, password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1', lock_version: member.reload.lock_version })
    assert_equal 200, result.status, result.body.inspect
    assert_equal 1, session_rows(member).count
    assert_equal 200, scaffold(:get, '/en/projects').status                    # (still signed in here)
  end

  test "a password set by someone else signs the user out everywhere" do
    member = data.member
    other = open_session
    other.post '/en/sessions', params: { login: member.login, password: GemData::PASSWORD }, as: :json
    assert_equal 1, session_rows(member).count
    sign_in(data.admin)
    assert_equal 200, scaffold(:put, "/en/users/#{member.id}", { password: 'set-by-admin-1', password_confirmation: 'set-by-admin-1', lock_version: member.reload.lock_version }).status
    assert_equal 0, session_rows(member).count
  end
end
