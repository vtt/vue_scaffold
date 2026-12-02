require 'test_helper'

# Join requests: every signed-in user lists the enabled groups (only their own
# groups show details) and asks to join one from its context menu; the
# group's own managers are emailed, managers above it see the request under
# "Pending group requests", and either approves or rejects it over the socket.
class JoinRequestsTest < ScaffoldTestCase
  include ActiveJob::TestHelper

  setup do
    @apollo, @top = data[:group], data[:top]                  # Apollo's team, under Administrators
    @apollo_manager = user('apollo_manager')
    VueScaffold::Membership.create!(user: @apollo_manager, group: @apollo, role: VueScaffold::Membership::MANAGER, enabled: true)
    @top_admin = user('top_admin')
    VueScaffold::Membership.create!(user: @top_admin, group: @top, role: VueScaffold::Membership::ADMIN, enabled: true)
    @hidden = VueScaffold::Group.create!(name: 'Hidden', enabled: false)
    @newbie = user('newbie')                                   # belongs to no group
    ActionMailer::Base.deliveries.clear
  end

  def rows(result) = items(result).index_by { |row| row['id'] }
  def join(group) = perform_enqueued_jobs { scaffold(:post, "/en/groups/#{group.id}/join") }
  def request_of(user, group) = VueScaffold::Membership.unscoped.find_by(user: user, group: group)
  def navbar(result) = result.body.dig('_navbar_', 'start').to_a.map { |item| item['label'] }

  test 'every signed-in user lists the enabled groups, with details only of their own' do
    sign_in(data.member)
    result = scaffold(:get, '/en/groups', { _pagination_: { size: 100 } })
    listed = rows(result)
    assert_equal VueScaffold::Group.unscoped.where(enabled: true).ids.sort, listed.keys.sort # not the disabled one
    refute_includes result.body.dig('_scaffold_', 'config', 'list', 'columns'), 'enabled' # site admins only
    other = listed[data[:other_group].id]
    assert_equal 'Projects: Gemini', other['name']['value']
    assert_equal '', other['memberships']['value'] # no access: blank
    assert_equal '', other['permissions']['value']
    own = listed[@apollo.id]
    refute_equal '', own['memberships']['value'] # their own group: its details
    assert own['_actions_']['join'] == false && other['_actions_']['join'] # asked only where not a member

    as(data.admin)
    result = scaffold(:get, '/en/groups', { _pagination_: { size: 100 } })
    assert_includes rows(result).keys, @hidden.id
    assert_includes result.body.dig('_scaffold_', 'config', 'list', 'columns'), 'enabled'
  end

  test "a group's history and notes stay with those who have access to it" do
    VueScaffold::Comment.create!(user: data.admin, commentable: data[:other_group], text: 'internal')
    assert_empty VueScaffold::Audit.authorized_query(@newbie).where(item_type: 'VueScaffold::Group')
    assert_empty VueScaffold::Comment.authorized_query(@newbie).where(commentable: data[:other_group])
    as(@newbie)
    assert_includes [ 403, 404 ], scaffold(:get, "/en/groups/#{@hidden.id}").status # a disabled group: not even its name
  end

  test 'asking to join makes a pending request that grants nothing, and emails only the group own managers' do
    sign_in(@newbie)
    result = join(@apollo)
    assert_equal 201, result.status
    request = request_of(@newbie, @apollo)
    assert_equal [ VueScaffold::Membership::PENDING, false ], [ request.status, request.enabled ]
    refute Project.authorized_query(@newbie.reload, 'read').exists?(id: data[:project].id) # no access yet
    mails = ActionMailer::Base.deliveries
    assert_equal [ 'apollo_manager@example.org' ], mails.flat_map(&:to) # not the admin of the group above, nor plain members
    assert_includes mails.first.subject, 'Projects: Apollo'
    assert_includes mails.first.text_part.body.to_s, 'Newbie (newbie, newbie@example.org)'
    assert_equal false, result.body.dig('item', '_actions_', 'join') # the row no longer offers it

    assert_equal 403, join(@apollo).status # once only
    assert_raises(ActiveRecord::RecordInvalid) { request.update!(enabled: true) } # enabled only once approved
  end

  test 'managers of the group and of the groups above it see the pending requests, and approve one' do
    as(@newbie); join(@apollo)
    as(@top_admin)
    assert_includes navbar(scaffold(:get, '/en/groups')), 'Pending group requests (1)'
    as(data.member)
    refute navbar(scaffold(:get, '/en/groups')).any? { |label| label.to_s.start_with?('Pending group requests') }

    as(@top_admin) # above the group: no email, but decides it here
    request = request_of(@newbie, @apollo)
    listed = rows(scaffold(:get, '/en/memberships', { _pagination_: { size: 100 } }))
    assert listed[request.id]['_actions_']['approve']
    refute listed[VueScaffold::Membership.unscoped.find_by(user: data.member).id]['_actions_']['approve'] # not a request
    ActionMailer::Base.deliveries.clear
    result = perform_enqueued_jobs { scaffold(:post, "/en/memberships/#{request.id}/approve") }
    assert_equal 200, result.status
    assert_equal [ VueScaffold::Membership::NORMAL, true ], request.reload.values_at(:status, :enabled)
    assert Project.authorized_query(@newbie.reload, 'read').exists?(id: data[:project].id) # access at once
    assert_equal [ 'newbie@example.org' ], ActionMailer::Base.deliveries.flat_map(&:to)
    assert_includes ActionMailer::Base.deliveries.sole.subject, 'You have joined'
    assert_equal 403, scaffold(:post, "/en/memberships/#{request.id}/approve").status # decided already
  end

  test 'a rejected request stays, so the user cannot ask again' do
    as(@newbie); join(@apollo)
    request = request_of(@newbie, @apollo)
    as(@apollo_manager)
    ActionMailer::Base.deliveries.clear
    assert_equal 200, perform_enqueued_jobs { scaffold(:post, "/en/memberships/#{request.id}/reject") }.status
    assert_equal [ VueScaffold::Membership::REJECTED, false ], request.reload.values_at(:status, :enabled)
    assert_includes ActionMailer::Base.deliveries.sole.text_part.body.to_s, 'declined'

    as(@newbie)
    group_row = rows(scaffold(:get, '/en/groups', { _pagination_: { size: 100 } }))[@apollo.id]
    assert_equal false, group_row['_actions_']['join']
    assert_equal 403, join(@apollo).status
  end

  test 'only managers of the group decide its requests' do
    as(@newbie); join(@apollo)
    request = request_of(@newbie, @apollo)
    outsider = user('outsider')
    VueScaffold::Membership.create!(user: outsider, group: data[:other_group], role: VueScaffold::Membership::MANAGER, enabled: true)
    as(outsider)
    assert_equal 403, scaffold(:post, "/en/memberships/#{request.id}/approve").status
    assert_equal VueScaffold::Membership::PENDING, request.reload.status
  end

  test 'site admins and service accounts are not offered to join' do
    refute VueScaffold::Group.join_authorized_for?(data.admin)
    @newbie.update!(immutable: true)
    refute VueScaffold::Group.join_authorized_for?(@newbie.reload)
  end
end
