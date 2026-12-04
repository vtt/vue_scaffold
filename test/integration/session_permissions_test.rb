require 'test_helper'

# The Sessions screen follows the Users rules: everyone sees and logs out
# their own sessions (every device); others' sessions show as their users
# do on the Users screen (group managers and admins: everyone but immutable
# users; members: the active users of their groups), and are logged out by
# those who may edit their users. Visitors' sessions: site admins only.
class SessionPermissionsTest < ScaffoldTestCase
  setup do
    @teammate = user('teammate')
    VueScaffold::Membership.create!(user: @teammate, group: data[:group], enabled: true)
    @outsider = user('outsider')
    VueScaffold::Membership.create!(user: @outsider, group: data[:other_group], enabled: true)
    @loner = user('loner') # in no group
    @kiosk = user('kiosk', immutable: true)
    VueScaffold::Membership.create!(user: @kiosk, group: data[:group], enabled: true)
    @sessions = { member: data.member, teammate: @teammate, outsider: @outsider, loner: @loner, kiosk: @kiosk, admin: data.admin, visitor: nil }.transform_values do |u|
      VueScaffold::Session.unscoped.create!(session_id: SecureRandom.hex(16), data: u ? { 'user_id' => u.id.to_s, 'login' => u.login } : {})
    end
  end

  def listed
    ids = items(scaffold(:get, '/en/sessions', { _pagination_: { page: 1, size: 100 }.to_json })).to_a.map { |i| i['id'] } # (refused: none)
    @sessions.select { |_, s| ids.include?(s.id) }.keys
  end

  def log_out(name) = scaffold(:delete, "/en/sessions/#{@sessions[name].id}").status

  test 'a member sees their own sessions and those of their groups, and logs out only their own' do
    sign_in(data.member)
    assert_equal %i[member teammate], listed
    assert_includes [ 403, 404 ], log_out(:teammate)
    assert_equal 200, log_out(:member) # their own, on another device
    assert_not VueScaffold::Session.exists?(@sessions[:member].id)
  end

  test 'a user in no group sees and logs out only their own' do
    sign_in(@loner)
    assert_equal %i[loner], listed
  end

  test 'a manager sees every session but immutable users and visitors, and logs out the users they edit' do
    data[:membership].update!(role: VueScaffold::Membership::MANAGER)
    sign_in(data.member)
    assert_equal %i[member teammate outsider loner admin], listed
    assert_equal 200, log_out(:teammate) # a member of their group
    assert_equal 200, log_out(:loner)    # in no group
    assert_includes [ 403, 404 ], log_out(:outsider)
    assert_includes [ 403, 404 ], log_out(:admin)
    assert_includes [ 403, 404 ], log_out(:kiosk)
  end

  test 'site admins see and log out every session; immutable users see none' do
    sign_in(data.admin)
    assert_equal @sessions.keys, listed
    assert_equal 200, log_out(:visitor)
    as(@kiosk)
    assert_empty listed
  end
end
