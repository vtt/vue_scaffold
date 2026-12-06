require 'test_helper'

# Immutable users (service accounts): only site admins see, change, delete or
# make them, or add them to groups. They can't reset their password, and
# their sessions never time out or lock.
class ImmutableUsersTest < ScaffoldTestCase
  setup do
    data[:membership].update!(role: VueScaffold::Membership::MANAGER) # the member manages the team
    @kiosk = user('kiosk', immutable: true)
    VueScaffold::Membership.create!(user: @kiosk, group: data[:group], enabled: true) # in the manager's own group
  end

  def logins(result) = items(result).map { |i| i.dig('login', 'value') }
  def form_columns(path) = scaffold(:get, path).body.dig('_panel_', 'components').map { |c| c['column'] }

  test 'a site admin sees the Immutable field, makes an immutable user, and changes one' do
    sign_in(data.admin)
    assert_includes form_columns('/en/users/new'), 'immutable'
    assert_includes form_columns("/en/users/#{@kiosk.id}/edit"), 'immutable'
    list = scaffold(:get, '/en/users').body.dig('_scaffold_')
    assert_not_includes list.dig('config', 'list', 'columns'), 'immutable' # no column: the login stands out
    kiosk = list['items'].find { |i| i.dig('login', 'value') == 'kiosk' }['login']
    plain = list['items'].find { |i| i.dig('login', 'value') == data.member.login }['login']
    assert_match(/color: #e0294d/, kiosk['style'])
    assert_match(/<span title="Immutable: Only site admins see/, kiosk['html'])
    assert_equal [ nil, nil ], plain.values_at('style', 'html')
    assert_includes list.dig('config', 'search', 'optional_columns'), 'immutable' # still searched
    found = scaffold(:get, '/en/users', { _searching_: { text: '', columns: { immutable: { operator: 'equals', value1: 'true', value2: '' } } }.to_json })
    assert_equal [ 'kiosk' ], logins(found)
    result = scaffold(:post, '/en/users', { login: 'scanner', name: 'Scanner', email: 'scanner@example.org', password: 'scanner-pass-1', password_confirmation: 'scanner-pass-1', immutable: true, enabled: true })
    assert_equal 201, result.status
    assert VueScaffold::User.find_by!(login: 'scanner').immutable
    assert_equal 200, scaffold(:put, "/en/users/#{@kiosk.id}", { name: 'Front desk', lock_version: @kiosk.reload.lock_version }).status
    assert_equal 'Front desk', @kiosk.reload.name
  end

  test 'an immutable user is never a site admin: refused on save, and the form unticks and disables Admin and Force password change' do
    assert_not VueScaffold::User.new(login: 'both', name: 'Both', email: 'both@example.org', password: 'both-pass-12', admin: true, immutable: true).valid?
    sign_in(data.admin)
    result = scaffold(:post, '/en/users', { login: 'both', name: 'Both', email: 'both@example.org', password: 'both-pass-12', password_confirmation: 'both-pass-12', admin: true, immutable: true, enabled: true })
    assert_equal 406, result.status
    assert_equal [ 'An immutable user cannot be a site admin' ], result.body.dig('errors', 'admin')
    admin_field = ->(path, params = {}) { scaffold(:get, path, params).body.dig('_panel_', 'components').find { |c| c['column'] == 'admin' } }
    # ticking Immutable refreshes the form: Admin off and disabled, its value still sent
    field = admin_field.('/en/users/new', { _refresh_: { immutable: { value: true }, admin: { value: true } }.to_json })
    assert_equal [ false, true, true ], [ field['value'], field.dig('options', 'disabled'), field.dig('options', 'submit') ]
    assert_equal false, admin_field.('/en/users/new', { _refresh_: { immutable: { value: false }, admin: { value: true } }.to_json }).dig('options', 'disabled')
    assert_equal true, admin_field.("/en/users/#{@kiosk.id}/edit").dig('options', 'disabled') # an immutable user's form
    # and Force password change with it (a kiosk user changes or resets no password of its own)
    force_field = ->(path, params = {}) { scaffold(:get, path, params).body.dig('_panel_', 'components').find { |c| c['column'] == 'force_password_change' } }
    field = force_field.('/en/users/new', { _refresh_: { immutable: { value: true }, force_password_change: { value: true } }.to_json })
    assert_equal [ false, true ], [ field['value'], field.dig('options', 'disabled') ]
    assert_equal false, force_field.('/en/users/new', { _refresh_: { immutable: { value: false }, force_password_change: { value: true } }.to_json }).dig('options', 'disabled')
    assert_equal true, force_field.("/en/users/#{@kiosk.id}/edit").dig('options', 'disabled')
    # an admin made immutable: Admin goes off with it
    boss = user('boss', admin: true)
    assert_equal 200, scaffold(:put, "/en/users/#{boss.id}", { immutable: true, admin: false, lock_version: boss.reload.lock_version }).status
    assert_equal [ true, false ], boss.reload.values_at(:immutable, :admin)
  end

  test 'a group manager neither sees nor touches immutable users, nor the field' do
    sign_in(data.member)
    assert_not_includes logins(scaffold(:get, '/en/users')), 'kiosk'
    assert_not_includes form_columns('/en/users/new'), 'immutable'
    assert_not_includes scaffold(:get, '/en/users').body.dig('_scaffold_', 'config', 'list', 'columns'), 'immutable'
    assert_includes [ 403, 404 ], scaffold(:put, "/en/users/#{@kiosk.id}", { name: 'Hacked', lock_version: @kiosk.lock_version }).status
    assert_includes [ 403, 404 ], scaffold(:delete, "/en/users/#{@kiosk.id}").status
    assert_equal 'Kiosk', @kiosk.reload.name
    assert_not_includes scaffold(:get, '/en/users').body.dig('_scaffold_', 'config', 'search', 'optional_columns'), 'immutable' # nor searched by it
    # not offered, and refused when asked for by id, to add to a group
    form = scaffold(:get, "/en/groups/#{data[:group].id}/add_user").body
    assert_not_includes form.dig('_panel_', 'components').find { |c| c['column'] == 'user' }.dig('options', 'select').values, 'kiosk'
    other = VueScaffold::Group.create!(name: 'Sub', parent: data[:group], enabled: true)
    assert_includes [ 401, 403 ], scaffold(:post, "/en/groups/#{other.id}/add_user", { user_id: @kiosk.id }).status
    assert_not VueScaffold::Membership.exists?(user_id: @kiosk.id, group_id: other.id)
    # nor made one: the field is ignored
    scaffold(:post, '/en/users', { login: 'sneaky', name: 'Sneaky', email: 'sneaky@example.org', password: 'sneaky-pass-1', password_confirmation: 'sneaky-pass-1', immutable: true, enabled: true })
    assert_equal false, VueScaffold::User.find_by(login: 'sneaky')&.immutable || false
  end

  test 'an immutable user cannot reset its password (answered as no such user)' do
    ActionMailer::Base.deliveries.clear
    post '/en/sessions/reset_password', params: { login: 'kiosk', email: 'kiosk@example.org' }, as: :json
    assert_equal 406, response.status
    assert_empty ActionMailer::Base.deliveries
  end

  test "its sessions are left out of other users' Sessions list" do
    VueScaffold::Session.unscoped.create!(session_id: SecureRandom.hex(16), data: { 'user_id' => @kiosk.id.to_s, 'login' => 'kiosk' })
    sign_in(data.member)
    assert_not_includes logins(scaffold(:get, '/en/sessions', { _pagination_: { page: 1, size: 100 }.to_json })), 'kiosk'
    reset!; sign_in(data.admin)
    assert_includes logins(scaffold(:get, '/en/sessions', { _pagination_: { page: 1, size: 100 }.to_json })), 'kiosk'
  end

  test 'in a group, an immutable user holds what the group grants, like any user, but changes nothing about itself' do
    project = data[:project]
    data[:group].permissions.find_by!(name: 'update', item: project).update!(permissible_self: true) # the team edits Apollo itself
    data[:group].permissions.create!(name: 'comment', item: project, permissible_self: true, permissible_descendants: false)
    bump(@kiosk)
    sign_in(@kiosk)
    assert_includes items(scaffold(:get, '/en/projects')).map { |i| i.dig('name', 'value') }, 'Apollo'
    assert_equal 200, scaffold(:put, "/en/projects/#{project.id}", { name: 'Apollo 2', lock_version: project.reload.lock_version }).status
    assert_equal 'Apollo 2', project.reload.name
    nesting = { parent: 'Project', parent_id: project.id, association: 'notes' }
    assert_equal 201, scaffold(:post, '/en/comments', { _nesting_: nesting, text: 'Checked in', commentable_id: project.id, commentable_type: 'Project' }).status
    assert_includes [ 403, 404 ], scaffold(:put, "/en/users/#{@kiosk.id}", { name: 'Me', lock_version: @kiosk.reload.lock_version }).status # not itself
  end

  test 'wrong passwords never lock an immutable user: the address that guessed waits instead' do
    (VueScaffold::Security.lockout_attempts + 2).times { post '/en/sessions', params: { login: 'kiosk', password: 'wrong' }, as: :json }
    post '/en/sessions', params: { login: 'kiosk', password: GemData::PASSWORD }, as: :json
    assert_equal 423, response.status # from here, for lockout_expiry
    post '/en/sessions', params: { login: 'kiosk', password: GemData::PASSWORD }, as: :json, env: { 'REMOTE_ADDR' => '10.9.8.7' }
    assert_equal 200, response.status # the account itself: never locked
  end

  test "a kiosk user's password follows none of the site's rules (never all spaces), and is never forced to change" do
    VueScaffold::Configuration.find_or_initialize_by(name: 'session_password_complexity').tap { |c| c.category = 'integer'; c.value = '3' }.then { |c| VueScaffold.trusted_write { c.save! } }
    VueScaffold::Model.clear_configs
    sign_in(data.admin)
    update = ->(values) { scaffold(:put, "/en/users/#{@kiosk.id}", values.merge(lock_version: @kiosk.reload.lock_version)) }
    assert_equal 200, update.call(password: '1234', password_confirmation: '1234').status
    assert @kiosk.reload.authenticate('1234')
    assert_equal 406, update.call(password: '    ', password_confirmation: '    ').status
    assert_equal 406, scaffold(:put, "/en/users/#{data.member.id}", { password: '1234', password_confirmation: '1234', lock_version: data.member.reload.lock_version }).status # (anyone else's: the rules)
    update.call(force_password_change: true)
    assert_not @kiosk.reload.force_password_change
    @kiosk.update_columns(force_password_change: true)                         # (were it set: no change asked, the session works)
    reset!
    post '/en/sessions', params: { login: 'kiosk', password: '1234' }, as: :json
    assert_equal 200, response.status
    assert_equal 200, scaffold(:get, '/en/projects').status
  end

  test "an immutable user has no profile, nor preferences in its record, and none of the platform's screens" do
    sign_in(@kiosk)
    assert_equal 403, scaffold(:get, '/en/users/profile').status
    VueScaffold.config.cache.clear
    profile = scaffold(:get, '/en/projects').body.dig('_navbar_', 'start').last
    assert_equal 'Kiosk', profile['label']                                        # its own name
    assert_nil profile['url']                                                     # which opens no profile
    assert_equal %w[fa-palette fa-sign-out-alt], profile['items'].map { |i| i['icon'] } # a theme to choose, signing out (one language here)
    %w[users groups memberships permissions sessions].each do |path|
      result = scaffold(:get, "/en/#{path}")
      assert(result.status != 200 || items(result).empty?, "an immutable user sees no #{path}")
    end
    # a theme, a language and list layouts are kept for the session, never in its record
    theme = VueScaffold.config.themes.last
    assert_equal theme, scaffold(:get, '/en/users/theme', { name: theme }).body.dig('_theme_', 'user')
    assert_equal theme, scaffold(:get, '/en/projects').body.dig('_navbar_', 'theme', 'user')
    assert_equal 200, scaffold(:get, '/en/users/language', { code: 'en' }).status
    assert_equal 200, scaffold(:put, '/en/projects/preferences', { hidden_columns: [ 'description' ] }).status
    assert_nil @kiosk.reload.data.to_h['preferences']
    @kiosk.update_columns(data: { 'preferences' => { 'theme' => theme, 'locale' => 'en' } }) # (were there any: ignored)
    assert_nil VueScaffold.user_theme(@kiosk)
    assert_nil VueScaffold.user_locale(@kiosk)
    reset!
    sign_in(@kiosk) # a new session: the site's again
    assert_nil scaffold(:get, '/en/projects').body.dig('_navbar_', 'theme', 'user')
  end
end
