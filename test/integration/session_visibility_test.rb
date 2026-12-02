require 'test_helper'

# Security > Sessions: a user in at least one group sees every session (read
# only); a user in none, only the one they're using; admins see all.
class SessionVisibilityTest < ScaffoldTestCase
  def session_for(user) = VueScaffold::Session.unscoped.create!(session_id: SecureRandom.hex(16), data: { 'user_id' => user.id.to_s, 'login' => user.login })
  def logins = items(scaffold(:get, '/en/sessions', { _pagination_: { page: 1, size: 100 }.to_json })).map { |i| i.dig('login', 'value') }

  test 'a user in a group sees every session' do
    stranger = user('stranger')
    session_for(stranger)
    VueScaffold::Session.unscoped.create!(session_id: SecureRandom.hex(16), data: {}) # a visitor's
    sign_in(data.member)
    assert_equal VueScaffold::Session.unscoped.count, logins.size
    assert_includes logins, 'stranger'
  end

  test "they can't log out someone else's session" do
    theirs = session_for(user('stranger'))
    sign_in(data.member)
    assert_equal 403, scaffold(:delete, "/en/sessions/#{theirs.id}").status
    assert VueScaffold::Session.unscoped.exists?(theirs.id)
  end

  test "an admin logs out anyone's session, which closes its sockets" do
    theirs = session_for(user('stranger'))
    sign_in(data.admin)
    closed = []
    cable = VueScaffold::Cable.singleton_class
    cable.alias_method :real_disconnect_sessions, :disconnect_sessions
    cable.define_method(:disconnect_sessions) { |ids| closed.concat(Array(ids)) }
    begin
      assert_equal 200, scaffold(:delete, "/en/sessions/#{theirs.id}").status
    ensure
      cable.alias_method :disconnect_sessions, :real_disconnect_sessions
      cable.remove_method :real_disconnect_sessions
    end
    assert_not VueScaffold::Session.unscoped.exists?(theirs.id)
    assert_includes closed, theirs.session_id
  end

  test 'a user in no group sees only the session they are using; admins see all' do
    loner = user('loner')
    session_for(data.member)
    session_for(loner) # another of their own
    sign_in(loner)
    assert_equal %w[loner], logins
    as(data.admin)
    assert_includes logins, 'member'
  end
end
