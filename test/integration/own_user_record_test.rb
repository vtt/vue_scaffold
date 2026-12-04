require 'test_helper'

# Everyone sees their own user record in the Users list, in no group too
# (they could already edit it: their profile).
class OwnUserRecordTest < ScaffoldTestCase
  def logins = items(scaffold(:get, '/en/users', { _pagination_: { page: 1, size: 100 } })).map { |i| i.dig('login', 'value') }

  test 'a user in no group sees their own record, and only that' do
    loner = user('loner')
    sign_in(loner)
    assert_equal [ 'loner' ], logins
    assert_equal 200, scaffold(:get, "/en/users/#{loner.id}").status
    assert_includes [ 403, 404 ], scaffold(:get, "/en/users/#{data.member.id}").status
  end

  test 'a user in no group adds notes about themselves: their Notes count opens (with none yet)' do
    loner = user('loner')
    sign_in(loner)
    row = items(scaffold(:get, '/en/users')).sole
    assert_equal({ 'style' => nil, 'value' => 0, 'link' => true }, row['notes'])
    nesting = { parent: 'VueScaffold::User', parent_id: loner.id, association: 'notes' }.to_json
    assert_equal 201, scaffold(:post, '/en/comments', { text: 'About me', commentable_type: 'VueScaffold::User', commentable_id: loner.id, _nesting_: nesting }).status
  end

  test 'a member sees their group and themselves; an immutable user still sees none' do
    sign_in(data.member)
    assert_includes logins, 'member'
    kiosk = user('kiosk', immutable: true)
    reset!
    sign_in(kiosk)
    result = scaffold(:get, '/en/users')
    assert(result.status != 200 || items(result).empty?, 'an immutable user sees no users') # (refused outright)
  end

  test "a member reads the users of their groups (and subgroups), not immutable ones, not others" do
    teammate = user('teammate'); VueScaffold::Membership.create!(user: teammate, group: data[:group], enabled: true)
    sub = VueScaffold::Group.create!(name: 'Apollo: support', parent: data[:group], enabled: true)
    helper = user('helper'); VueScaffold::Membership.create!(user: helper, group: sub, enabled: true)
    kiosk = user('kiosk', immutable: true); VueScaffold::Membership.create!(user: kiosk, group: data[:group], enabled: true)
    outsider = user('outsider'); VueScaffold::Membership.create!(user: outsider, group: data[:other_group], enabled: true)
    sign_in(data.member)
    assert_equal %w[helper member teammate], (logins & %w[helper member teammate kiosk outsider admin]).sort
  end
end
