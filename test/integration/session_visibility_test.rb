require 'test_helper'

# Security > Sessions: a user sees their own sessions and those of the
# members of their groups and subgroups (read only); admins see all.
class SessionVisibilityTest < ScaffoldTestCase
  def session_for(user) = VueScaffold::Session.unscoped.create!(session_id: SecureRandom.hex(16), data: { 'user_id' => user.id.to_s, 'login' => user.login })
  def logins = items(scaffold(:get, '/en/sessions', { _pagination_: { page: 1, size: 100 }.to_json })).map { |i| i.dig('login', 'value') }

  test "a member sees the sessions of their group's members and their own, not outsiders' or visitors'" do
    mate = user('mate')
    VueScaffold::Membership.create!(user: mate, group: data[:group], enabled: true)
    sub = VueScaffold::Group.create!(name: 'Sub', parent: data[:group], enabled: true)
    junior = user('junior')
    VueScaffold::Membership.create!(user: junior, group: sub, enabled: true)
    stranger = user('stranger')
    frozen = user('frozen', immutable: true)
    VueScaffold::Membership.create!(user: frozen, group: data[:group], enabled: true)
    [ mate, junior, stranger, frozen, data.member ].each { |u| session_for(u) }
    VueScaffold::Session.unscoped.create!(session_id: SecureRandom.hex(16), data: {}) # a visitor's

    sign_in(data.member)
    assert_equal %w[junior mate member member], logins.compact.sort # this session and the other one
    assert_not_includes logins, nil
  end

  test "they can't log out someone else's session" do
    mate = user('mate')
    VueScaffold::Membership.create!(user: mate, group: data[:group], enabled: true)
    theirs = session_for(mate)
    sign_in(data.member)
    assert_equal 403, scaffold(:delete, "/en/sessions/#{theirs.id}").status
    assert VueScaffold::Session.unscoped.exists?(theirs.id)
  end

  test 'a user in no group sees only their own sessions; admins see all' do
    loner = user('loner')
    session_for(data.member)
    sign_in(loner)
    assert_equal %w[loner], logins
    as(data.admin)
    assert_includes logins, 'member'
  end
end
