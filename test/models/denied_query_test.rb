require 'test_helper'

# VueScaffold.denied_query? relies on Rails' internal null_relation?.
# If a Rails upgrade changes how `none` propagates, these fail instead of
# authorization silently granting access (as happened with to_sql in Rails 7).
class DeniedQueryTest < ActiveSupport::TestCase
  test 'none is denied' do
    assert VueScaffold.denied_query?(VueScaffold::User.none)
    assert VueScaffold.denied_query?(nil)
  end

  test 'merging none stays denied' do
    assert VueScaffold.denied_query?(VueScaffold::User.where(enabled: true).merge(VueScaffold::User.none))
    assert VueScaffold.denied_query?(VueScaffold::User.unscoped.merge(VueScaffold::User.none))
  end

  test 'none OR a grant is not denied' do
    refute VueScaffold.denied_query?(VueScaffold::User.none.or(VueScaffold::User.where(admin: true)))
  end

  test 'ordinary relations are not denied' do
    refute VueScaffold.denied_query?(VueScaffold::User.unscoped)
    refute VueScaffold.denied_query?(VueScaffold::User.where('1=0')) # empty by data, not by authorization
  end
end

class ModelAuthorizationTest < ActiveSupport::TestCase
  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
  end

  def user(login) = VueScaffold::User.create!(login: login, name: login.capitalize, email: "#{login}@example.org", password: GemData::PASSWORD, enabled: true)

  test 'a member is granted only what their team allows' do
    member = @data.member
    assert Project.authorized_for?(member, 'read')
    assert @data[:project].authorized_for?(member, 'read')
    refute @data[:other_project].authorized_for?(member, 'read')
    assert @data[:task].authorized_for?(member, 'update')
    refute @data[:project].authorized_for?(member, 'update') # descendants only
    refute VueScaffold::User.authorized_for?(member, 'create')
    refute VueScaffold::Group.authorized_for?(member, 'create')
    refute VueScaffold::Configuration.authorized_for?(member, 'read')
  end

  test 'admin is granted everything' do
    assert VueScaffold::User.authorized_for?(@data.admin, 'create')
    assert VueScaffold::Configuration.authorized_for?(@data.admin, 'update')
  end

  test 'group managers can create users; plain members cannot' do
    refute VueScaffold::User.authorized_for?(@data.member, 'create') # role 0 (member)
    manager = user('manager')
    VueScaffold::Membership.create!(user: manager, group: @data[:group], enabled: true, role: 1)
    assert VueScaffold::User.authorized_for?(manager.reload, 'create')
  end

  test 'a user without memberships can access nothing' do
    newbie = user('newbie')
    [ Project, Task, VueScaffold::Configuration, VueScaffold::User ].each do |model|
      permission = model == VueScaffold::User ? 'create' : 'read'
      refute model.authorized_for?(newbie, permission), "#{model} #{permission}"
      assert_equal 0, model.authorized_query(newbie, permission).count, "#{model} rows"
    end
    assert_equal 0, VueScaffold::Group.authorized_query(newbie, 'read').count # list allowed but empty
  end

  test 'disabled users are denied' do
    @data.member.update!(enabled: false)
    refute Project.authorized_for?(@data.member, 'read')
  end
end

# When the Anonymous group may comment nowhere, visitors read no notes: the
# Comments menu and screen stay hidden from them (an empty query that is
# recognizably denied).
class VisitorCommentsTest < ActiveSupport::TestCase
  test 'nothing granted to the Anonymous group: visitors may not list notes' do
    VueScaffold::Group.ensure_anonymous!
    assert VueScaffold.denied_query?(VueScaffold::Comment.authorized_query(nil))
    assert_not VueScaffold::Comment.authorized_for?(nil, 'read')
  end
end
