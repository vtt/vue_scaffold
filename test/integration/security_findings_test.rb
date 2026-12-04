require 'test_helper'

# Regressions for the pre-release security review: what a form's type picker
# lists, adding site admins to groups, opening platform records by id past
# the list rules, and a simulation outliving the admin's rights.
class SecurityFindingsTest < ScaffoldTestCase
  def item_select(result) = result.body.dig('_panel_', 'components')&.find { |c| c['column'] == 'item' }&.dig('options', 'select')

  test "a form's type picker takes only the types it offers, and lists records only where the user may" do
    Vault.create!(name: 'TOP-SECRET-VAULT') # a model with no rules: site admins only
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)           # the member administers Apollo's team
    VueScaffold::Group.create!(name: 'Apollo: support', parent: data[:group], enabled: true) # (a group to grant to)
    sign_in(data.member)
    %w[Vault VueScaffold::Session VueScaffold::Configuration NotAModel].each do |type|
      result = scaffold(:get, '/en/permissions/new', { _refresh_: { item_type: { value: type } }.to_json })
      assert_equal 200, result.status
      assert_not_includes item_select(result).to_s, 'TOP-SECRET-VAULT', type
      assert_not_includes item_select(result).to_s, 'member', type # (sessions carry logins)
    end
    projects = item_select(scaffold(:get, '/en/permissions/new', { _refresh_: { item_type: { value: 'Project' } }.to_json }))
    assert_equal [ 'Apollo' ], projects.to_a.map(&:last)                       # a type with rules: as they allow
  end

  test "managers can't add site admins (or immutable users) to their groups" do
    data[:membership].update!(role: VueScaffold::Membership::MANAGER)
    kiosk = user('kiosk', immutable: true)
    sign_in(data.member)
    [ data.admin, kiosk ].each do |someone|
      assert_includes [ 401, 403 ], scaffold(:post, "/en/groups/#{data[:group].id}/add_user", { user_id: someone.id }).status
      assert_not VueScaffold::Membership.exists?(user_id: someone.id, group_id: data[:group].id)
    end
    picker = scaffold(:get, "/en/groups/#{data[:group].id}/add_user").body.dig('_panel_', 'components').find { |c| c['column'] == 'user' }
    assert_not_includes picker.dig('options', 'select').values, data.admin.login # not offered either
  end

  test 'groups, permissions and memberships open by id only as their lists show them' do
    data[:membership].update!(role: VueScaffold::Membership::MANAGER)
    outsider = user('outsider')
    theirs = VueScaffold::Membership.create!(user: outsider, group: data[:other_group], enabled: true)
    grant = data[:other_group].permissions.first
    sign_in(data.member)
    assert_includes [ 403, 404 ], scaffold(:get, "/en/groups/#{data[:other_group].id}").status
    assert_includes [ 403, 404 ], scaffold(:get, "/en/permissions/#{grant.id}").status
    assert_includes [ 403, 404 ], scaffold(:get, "/en/memberships/#{theirs.id}").status
    assert_equal 200, scaffold(:get, "/en/groups/#{data[:group].id}").status   # their own: yes
    assert_equal 200, scaffold(:get, "/en/memberships/#{data[:membership].id}").status
  end

  test 'a simulation ends when the person signed in is a site admin no more' do
    boss = user('boss', admin: true)
    sign_in(boss)
    assert_equal 200, scaffold(:get, "/en/users/#{data.member.id}/simulate").status
    acting = -> { scaffold(:get, '/en/projects').body.dig('_navbar_', 'start').last['label'] }
    assert_equal 'Member', acting.call                                         # simulating
    VueScaffold::User.where(id: boss.id).update_all(admin: false) # (update_columns skips a stale object)
    VueScaffold.config.cache.clear
    assert_equal 'Boss', acting.call                                           # themselves again
  end
end
