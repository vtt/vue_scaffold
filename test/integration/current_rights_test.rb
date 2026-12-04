require 'test_helper'

# Authorization judges the person signed in as stored now: rights cached per
# user (group ids, permissions, queries) are rebuilt when a membership, a
# permission or a group changes, on both sides of a move.
class CurrentRightsTest < ScaffoldTestCase
  test 'a membership given to someone else takes its rights from the user it was taken from' do
    member = data.member
    assert_includes member.group_ids, data[:group].id # (cached)
    data[:membership].update!(user: user('heir'))
    assert_not_includes VueScaffold::User.find(member.id).group_ids, data[:group].id
    sign_in(member)
    assert_includes [ 401, 403, 404 ], scaffold(:get, "/en/tasks/#{data[:task].id}").status
  end

  test 'a permission moved to another group leaves the members of the group it was in' do
    member = data.member
    sign_in(member)
    assert_equal 200, scaffold(:get, "/en/tasks/#{data[:task].id}").status # (rights cached)
    data[:group].permissions.each { |p| p.update!(group: data[:other_group]) }
    assert_includes [ 401, 403, 404 ], scaffold(:get, "/en/tasks/#{data[:task].id}").status
  end

  test 'a site admin demoted while signed in is judged as stored on the next command' do
    boss = user('boss', admin: true)
    sign_in(boss)
    assert_equal 200, scaffold(:get, '/en/configurations').status
    VueScaffold::User.where(id: boss.id).update_all(admin: false) # (SQL: no callbacks, no cache bump)
    assert_includes [ 401, 403 ], scaffold(:get, '/en/configurations').status
  end
end
