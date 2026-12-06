require 'test_helper'

# The profile (a user's own record): the login shown, not changed; Enabled
# and Force password change for someone else to set; a new password only
# with the current one (a user without one: after a recent sign-in); the
# single sign-on buttons in a row of their own.
class ProfileTest < ScaffoldTestCase
  def member = data.member
  def profile = scaffold(:get, '/en/users/profile').body['_dialog_']
  def column(dialog, name) = dialog['components'].find { |component| component['column'] == name }
  def update(user, values) = scaffold(:put, "/en/users/#{user.id}", values.merge(lock_version: user.reload.lock_version)) # (the Users screen)
  def save_profile(user, values) = scaffold(:put, '/en/users/profile', values.merge(lock_version: user.reload.lock_version))

  test 'the profile hides Login, Enabled and Force password change, and names the new password' do
    sign_in(member)
    dialog = profile
    assert_nil column(dialog, 'login')
    assert_nil column(dialog, 'enabled')
    assert_nil column(dialog, 'force_password_change')
    assert_equal 'New password', column(dialog, 'password')['label']
    assert_equal 'New password confirmation', column(dialog, 'password_confirmation')['label']
    columns = dialog['components'].map { |component| component['column'] }
    assert_equal columns.index('password') - 1, columns.index('current_password') # (asked first)
    assert_includes column(dialog, 'current_password')['options']['description'], 'Reset your password'
  end

  test "a user doesn't change their own login, Enabled or Force password change, whatever they send" do
    sign_in(member)
    result = save_profile(member, { name: 'Renamed', login: 'hijacked', enabled: false, force_password_change: true })
    assert_equal 200, result.status
    member.reload
    assert_equal [ 'Renamed', 'member', true, false ], [ member.name, member.login, member.enabled, !!member.force_password_change ]
    assert_equal 200, update(member, { name: 'Renamed again', login: 'hijacked', enabled: false }).status # (nor on the Users screen)
    assert_equal [ 'Renamed again', 'member', true ], member.reload.then { |m| [ m.name, m.login, m.enabled ] }
  end

  test 'the profile saves with its own command, always the signed-in user\'s record' do
    sign_in(member)
    other = data.admin
    result = scaffold(:put, '/en/users/profile', { id: other.id, name: 'Not yours', lock_version: member.reload.lock_version })
    assert_equal 200, result.status
    assert_equal 'Not yours', member.reload.name
    assert_not_equal 'Not yours', other.reload.name
    assert_equal '/en/users/profile', profile['buttons'].find { |button| button['primary'] }['url']
  end

  test 'a site admin changes none of them on their own record either, and still does on others' do
    admin = data.admin
    sign_in(admin)
    assert_nil column(scaffold(:get, "/en/users/#{admin.id}/edit").body['_panel_'], 'enabled')
    update(admin, { login: 'renamed-admin', enabled: false })
    assert_equal [ admin.login, true ], admin.reload.then { |a| [ a.login, a.enabled ] }
    assert_equal 200, update(member, { login: 'member2', force_password_change: true }).status
    assert_equal [ 'member2', true ], member.reload.then { |m| [ m.login, m.force_password_change ] }
  end

  test 'a new password needs the current one: none or a wrong one is refused, on that field' do
    sign_in(member)
    digest = member.reload.password_digest
    result = save_profile(member, { current_password: '', password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1' })
    assert_equal 406, result.status
    assert result.body.dig('errors', 'current_password').present?
    result = save_profile(member, { current_password: 'not-my-password', password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1' })
    assert_equal 406, result.status
    assert_equal 'The current password is wrong', result.body.dig('errors', 'current_password', 0)
    assert_equal digest, member.reload.password_digest
    assert_equal 200, save_profile(member, { current_password: GemData::PASSWORD, password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1' }).status
    assert member.reload.authenticate('brand-new-pass-1')
    assert_equal 200, save_profile(member, { name: 'Just a name' }).status # (no new password: nothing asked)
  end

  test 'no other way to a new own password: the Users screen, a _batch_ mark, spaces' do
    sign_in(member)
    digest = member.reload.password_digest
    values = { password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1' }
    assert_equal 406, update(member, values).status
    assert_equal 406, update(member, values.merge(_batch_: true)).status
    assert_equal 406, save_profile(member, values.merge(_batch_: true)).status
    spaces = { password: ' ' * 12, password_confirmation: ' ' * 12 }
    assert_equal 406, save_profile(member, spaces).status                      # (spaces: still a new password, the current one asked)
    result = save_profile(member, spaces.merge(current_password: GemData::PASSWORD))
    assert_equal 406, result.status
    assert_includes result.body.dig('errors', 'password', 0), 'At least'       # (and never taken)
    assert_equal digest, member.reload.password_digest
  end

  test "the model keeps a user's own fixed columns and password on any path (an import, a restore), site admins included" do
    admin = data.admin
    user('admin2', admin: true)
    Thread.current[:current_user] = admin
    assert_not admin.reload.update(login: 'renamed-admin')
    assert_not admin.reload.update(immutable: true, admin: false)
    admin.reload.login = 'renamed-admin'
    assert_raises(ActiveRecord::RecordNotSaved) { admin.save!(validate: false) }
    assert_not admin.reload.update(password: 'brand-new-pass-1')
    assert_equal 'admin', admin.reload.login
    assert VueScaffold.trusted_write { admin.update(password: 'brand-new-pass-1') } # (the platform's own: a reset)
    assert member.reload.update(login: 'member2')                              # (another's: as the rules allow)
  ensure
    Thread.current[:current_user] = nil
  end

  test "a site admin's batch over the users leaves out their own row" do
    admin = data.admin
    sign_in(admin)
    marks = [ admin, member ].map { |u| { id: u.id, label: u.login, lock_version: u.reload.lock_version } }
    result = scaffold(:put, '/en/users/0', { _batch_: marks, enabled: false })
    assert_equal 200, result.status
    assert admin.reload.enabled
    assert_not member.reload.enabled
  end

  test "a site admin's own password changes on their profile only; another's needs no current password" do
    admin = data.admin
    sign_in(admin)
    result = update(admin, { password: 'brand-new-pass-1', password_confirmation: 'brand-new-pass-1' }) # (the Users screen: no current password field)
    assert_equal 406, result.status
    assert_includes result.body.dig('errors', 'password', 0), 'profile'
    assert_equal 200, update(member, { password: 'set-by-admin-1', password_confirmation: 'set-by-admin-1' }).status
    assert member.reload.authenticate('set-by-admin-1')
  end

  test 'a user without a password (single sign-on only) sets one after a recent sign-in, and is asked to sign in again later' do
    sign_in(member)
    VueScaffold::User.where(id: member.id).update_all(password_digest: nil)    # (signed in with single sign-on)
    assert_nil column(profile, 'current_password')
    travel 11.minutes do
      result = save_profile(member, { password: 'first-pass-12', password_confirmation: 'first-pass-12' })
      assert_equal 406, result.status
      assert_equal "To set a password, confirm it's you first", result.body.dig('errors', 'password', 0)
      assert_equal '/en/sessions/confirm', result.body['_confirm_']                # (the form asks, then sends it again)
    end
    assert_equal 200, save_profile(member, { password: 'first-pass-12', password_confirmation: 'first-pass-12' }).status
    assert member.reload.authenticate('first-pass-12')
  end

  test 'with password resets off, the current password points to an administrator' do
    VueScaffold::Configuration.find_or_initialize_by(name: 'session_reset_password_enabled').tap { |c| c.category = 'boolean'; c.value = 'false' }.then { |c| VueScaffold.trusted_write { c.save! } }
    VueScaffold::Model.clear_configs
    sign_in(member)
    assert_includes column(profile, 'current_password')['options']['description'], 'administrator'
  end

  test "a site admin can't make themselves immutable, and can give up Admin" do
    admin = data.admin
    other_admin = user('admin2', admin: true)                                  # (someone left to administer)
    sign_in(admin)
    dialog = profile
    assert_nil column(dialog, 'immutable')
    assert column(dialog, 'admin')
    update(admin, { immutable: true })
    assert_not admin.reload.immutable
    assert admin.admin
    assert_equal 200, save_profile(admin, { admin: false }).status
    assert_not admin.reload.admin
    assert other_admin.reload.admin
  end

  test 'the last site admin stays one: not unticked, disabled, made immutable or deleted' do
    admin = data.admin
    VueScaffold::User.where(admin: true).where.not(id: admin.id).update_all(admin: false)
    sign_in(admin)
    result = update(admin, { admin: false })
    assert_equal 406, result.status
    assert_equal 'The last site admin stays one: make another user a site admin first', result.body.dig('errors', 'admin', 0)
    assert admin.reload.admin
    admin.enabled = false
    assert_not VueScaffold.trusted_write { admin.save }                      # (not even the platform's own writes)
    assert admin.errors[:enabled].any?
    admin.reload.immutable = true
    admin.admin = true
    assert_not admin.valid?
    assert_not VueScaffold.trusted_write { admin.reload.destroy }
    assert VueScaffold::User.exists?(admin.id)
    other = user('admin2', admin: true)                                        # another site admin: then it may go
    assert_equal 200, update(admin, { admin: false }).status
    assert_not admin.reload.admin
    assert other.reload.admin
  end

  test "the users list colors a site admin's login (no Admin column), and Admin is still searched" do
    sign_in(data.admin)
    result = scaffold(:get, '/en/users')
    assert_not_includes result.body.dig('_scaffold_', 'config', 'list', 'columns'), 'admin'
    row = items(result).find { |item| item['id'] == data.admin.id }
    assert_includes row.dig('login', 'style'), '#3e8ed0'
    assert_includes VueScaffold::User.vs_normalized_config.dig('search', 'optional_columns'), 'admin'
  end
end
