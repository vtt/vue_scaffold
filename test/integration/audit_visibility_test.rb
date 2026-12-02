require 'test_helper'

# A user sees the audit trail of what they may read: the audits of records
# whose details their read rules show (vs_detail_query), and the history of deleted records they could read
# where those records lived.
class AuditVisibilityTest < ScaffoldTestCase
  setup do
    @project, @other = data[:project], data[:other_project]
    @team = data[:group] # read on Apollo and everything under it
    @manager = user('manager'); VueScaffold::Membership.create!(user: @manager, group: @team, role: 1, enabled: true)
    @teammate = user('teammate'); VueScaffold::Membership.create!(user: @teammate, group: @team, enabled: true)
    @outsider = user('outsider'); VueScaffold::Membership.create!(user: @outsider, group: data[:other_group], enabled: true)
    @loner = user('loner')
  end

  def visible(user, record) = VueScaffold::Audit.authorized_query(user.reload).where(item_type: record.class.name, item_id: record.id)

  test 'users see exactly the audits of the records they may read' do
    Task.create!(project: @project, name: 'Dock').update!(done: true)
    Task.create!(project: @other, name: 'Rendezvous').update!(done: true)
    VueScaffold::Comment.create!(user: data.admin, commentable: @project, text: 'mine')
    VueScaffold::Comment.create!(user: data.admin, commentable: @other, text: 'theirs')
    [ data.member, @manager, @teammate, @outsider, @loner ].each do |u|
      u.reload
      shown = VueScaffold::Audit.authorized_query(u).pluck(:id).to_set
      VueScaffold::Audit.unscoped.find_each do |audit|
        klass = audit.item_type.safe_constantize
        next unless klass.respond_to?(:authorized_query) && klass.unscoped.exists?(id: audit.item_id)
        # the records whose details they may see (every enabled group is
        # listed, but only their own groups' history is shown)
        readable = klass.vs_detail_query(u).exists?(id: audit.item_id)
        assert_equal readable, shown.include?(audit.id), "#{u.login}: audit of #{audit.item_type} #{audit.item_id} (#{audit.event})"
      end
    end
  end

  test 'the history of a deleted record stays visible where it lived' do
    mine = Task.create!(project: @project, name: 'Temp'); mine.update!(done: true); mine.destroy!
    theirs = Task.create!(project: @other, name: 'Temp 2'); theirs.destroy!
    assert_equal %w[created deleted updated], visible(data.member, mine).pluck(:event).sort
    assert_empty visible(data.member, theirs)
    assert_equal %w[created deleted], visible(@outsider, theirs).pluck(:event).sort
    assert_empty visible(@loner, mine)
  end

  test 'membership audits follow the membership rules' do
    disabled = VueScaffold::Membership.create!(user: user('off'), group: @team, enabled: false)
    frozen = VueScaffold::Membership.create!(user: user('frozen', immutable: true), group: @team, enabled: true)
    assert_empty visible(@teammate, disabled)     # plain members see active memberships only
    assert_empty visible(@teammate, frozen)       # nobody sees immutable users' memberships
    assert_not_empty visible(@manager, disabled)  # managers see all memberships of their groups
    assert_empty visible(@manager, frozen)
    assert_not_empty visible(data.admin, frozen)
  end

  test 'comment audits follow what the comments are about' do
    mine = VueScaffold::Comment.create!(user: data.admin, commentable: @project, text: 'mine')
    theirs = VueScaffold::Comment.create!(user: data.admin, commentable: @other, text: 'theirs')
    assert_not_empty visible(data.member, mine)
    assert_empty visible(data.member, theirs)
  end

  test 'over the socket: the audit list, nested audits and details' do
    dock = Task.create!(project: @project, name: 'Dock'); dock.update!(done: true)
    rendezvous = Task.create!(project: @other, name: 'Rendezvous'); rendezvous.update!(done: true)
    mine = VueScaffold::Audit.unscoped.find_by!(item_type: 'Task', item_id: dock.id, event: 'updated')
    theirs = VueScaffold::Audit.unscoped.find_by!(item_type: 'Task', item_id: rendezvous.id, event: 'updated')
    sign_in(data.member)
    listed = items(scaffold(:get, '/en/audits', { _pagination_: { size: 100 } })).map { |row| row['id'] }
    assert_includes listed, mine.id
    assert_not_includes listed, theirs.id

    # a row's audit count matches its nested audit list
    row = items(scaffold(:get, '/en/tasks', { _pagination_: { size: 100 } })).find { |r| r['id'] == dock.id }
    nested = scaffold(:get, '/en/audits', { _nesting_: { parent: 'Task', parent_id: dock.id, association: 'audits' } })
    assert_equal row.dig('audits', 'value'), items(nested).size

    assert_equal 200, scaffold(:get, "/en/audits/#{mine.id}/details").status
    assert_includes [ 403, 404 ], scaffold(:get, "/en/audits/#{theirs.id}/details").status
  end
end
