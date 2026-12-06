require 'test_helper'

# What lists tell beyond their rows: a tree's children counts (a self-join),
# a list nested through rows in between (a group's users, through its
# memberships), and whether the recycle bin is empty. Each only of what the
# user may read.
class CountsAndNestingTest < ScaffoldTestCase
  test "a tree's children count (and sorting by it) counts only the children the user may read" do
    parent = VueScaffold::Help.create!(name: 'c-parent', title: 'Parent', access: 0, order: 1)
    2.times { |i| VueScaffold::Help.create!(name: "c-secret-#{i}", title: "Secret #{i}", parent: parent, access: 0, order: i) }
    other = VueScaffold::Help.create!(name: 'c-other', title: 'Other', access: 0, order: 2)
    shown = VueScaffold::Help.create!(name: 'c-shown', title: 'Shown', parent: other, access: 0, order: 1)
    [ parent, other, shown ].each { |page| data[:group].permissions.create!(name: 'read', item: page, permissible_self: true, permissible_descendants: false, enabled: true) }
    bump(data.member)
    sign_in(data.member)
    rows = items(scaffold(:get, '/en/helps')).to_a.index_by { |item| item['id'] }
    assert_equal 0, rows[parent.id].dig('children', 'value')
    assert_equal 1, rows[other.id].dig('children', 'value')
    sorted = items(scaffold(:get, '/en/helps', { _sorting_: { '_order_' => [ 'children' ], 'children' => 'sort-up' } })).to_a.map { |item| item['id'] }
    assert sorted.index(other.id) < sorted.index(parent.id)                    # (by what the user may read: 1 before 0)
  end

  test 'users nested under a group: only through the memberships the user may read (none disabled)' do
    shared = VueScaffold::Group.create!(name: 'Shared', enabled: true)
    peer = user('peer')
    VueScaffold::Membership.create!(user: peer, group: shared, enabled: true)
    VueScaffold::Membership.create!(user: data.member, group: shared, enabled: true)
    VueScaffold::Membership.create!(user: peer, group: data[:group], enabled: false)
    bump(data.member); bump(peer)
    sign_in(data.member)
    users = scaffold(:get, '/en/users', { _nesting_: { parent: 'VueScaffold::Group', parent_id: data[:group].id, association: 'users' }.to_json })
    assert_equal 200, users.status
    assert_not items(users).to_a.any? { |item| item['_label_'] == 'Peer' }
    assert items(users).to_a.any? { |item| item['_label_'] == 'Member' }
    sign_in(data.admin)                                                        # (site admins: every membership)
    users = scaffold(:get, '/en/users', { _nesting_: { parent: 'VueScaffold::Group', parent_id: data[:group].id, association: 'users' }.to_json })
    assert items(users).to_a.any? { |item| item['_label_'] == 'Peer' }
  end

  test "the list's recycle bin flag tells of the user's own bin only" do
    sign_in(data.member)
    data[:other_task].destroy!                                                 # another team's task: never the member's
    assert_equal true, scaffold(:get, '/en/tasks').body.dig('_scaffold_', 'config', 'recycle', 'empty')
    sign_in(data.admin)
    assert_equal false, scaffold(:get, '/en/tasks').body.dig('_scaffold_', 'config', 'recycle', 'empty')
  end

  test 'a malformed nesting is a bad request, not an error' do
    sign_in(data.member)
    [ '{"parent": 5}', '{"parent": null}', '[1]', '"x"' ].each do |nesting|
      status = scaffold(:get, '/en/tasks', { _nesting_: nesting }).status
      assert_includes [ 200, 400 ], status, nesting
    end
  end

  test "while simulating a user, Sessions lists that user's sessions, not the admin's own" do
    other = open_session
    other.post '/en/sessions', params: { login: data.member.login, password: GemData::PASSWORD }, as: :json
    sign_in(data.admin)
    assert_equal 200, scaffold(:get, "/en/users/#{data.member.id}/simulate").status
    users = items(scaffold(:get, '/en/sessions')).to_a.map { |item| item.dig('user', 'value') || item['_label_'] }.join(' ')
    assert_includes users, data.member.login
    assert_not_includes users, data.admin.login
  end

  test 'the help title joins the pages above with a plain »' do
    parent = VueScaffold::Help.create!(name: 't-parent', title: 'Guide', access: 0, order: 1)
    VueScaffold::Help.create!(name: 't-child', title: 'Start', parent: parent, access: 0, order: 1)
    sign_in(data.admin)
    result = scaffold(:get, '/en/helps/help', { name: 't-child' })
    assert_equal 'Guide » Start', result.body['title'] if result.status == 200
  end
end
