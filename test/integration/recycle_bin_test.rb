require 'test_helper'

# Recycle bin: recovering is all or nothing per record (with everything
# deleted along with it), refuses what would break uniqueness or has lost
# its parent, and every action is limited to what the user may see.
class RecycleBinTest < ScaffoldTestCase
  def deleted_audit(record) = VueScaffold::Audit.unscoped.find_by!(item_type: record.class.name, item_id: record.id, event: 'deleted')

  def delete_record(path, record)
    assert_equal 200, scaffold(:delete, "#{path}/#{record.id}", { lock_version: record.try(:lock_version) }.compact).status
    deleted_audit(record)
  end

  def recover(path, *audits)
    params = audits.size > 1 ? { _batch_: audits.map { |a| { 'id' => a.id } } } : {}
    scaffold(:post, "#{path}/#{audits.size > 1 ? 'x' : audits.first.id}/recycle_recover", params)
  end

  def notice(result) = CGI.unescapeHTML(result.body.dig('_message_', 'text').to_s) # (as it reads: its labels are escaped)

  test 'a record whose unique name was taken meanwhile stays in the bin, with a message' do
    sign_in(data.admin)
    audit = delete_record('/en/tasks', data[:task])
    Task.create!(project: data[:project], name: 'Launch')
    result = recover('/en/tasks', audit)
    assert_equal 200, result.status
    assert_match(/Could not recover 'Launch.*': .*already been taken/, notice(result))
    assert_equal 'deleted', audit.reload.event
    assert_equal 1, Task.where(project: data[:project], name: 'Launch').count
  end

  test 'a group tree is recovered whole or not at all' do
    team = data[:group]
    s = VueScaffold::Group.create!(name: 'S', parent: team)
    t = VueScaffold::Group.create!(name: 'T', parent: s)
    [ s, t ].each { |g| VueScaffold::Permission.create!(group: g, name: 'read', item: data[:project], permissible_self: true, permissible_descendants: true) }
    VueScaffold::Membership.create!(group: t, user: data.member, enabled: true)
    sign_in(data.admin)
    audit = delete_record('/en/groups', s)
    blocker = VueScaffold::Group.create!(name: 'T', parent: team) # a child's name is taken
    result = recover('/en/groups', audit)
    assert_match(/Could not recover 'T'/, notice(result))
    assert_not VueScaffold::Group.exists?(s.id)
    assert_equal 0, VueScaffold::Permission.where(group_id: [ s.id, t.id ]).count
    assert_equal [ 'deleted' ], VueScaffold::Audit.unscoped.where(id: [ audit.id ] + VueScaffold::Audit.nested_children_ids([ audit.id ])).distinct.pluck(:event)
    blocker.destroy!
    assert_nil recover('/en/groups', audit).body['_message_']
    assert_equal s.id, VueScaffold::Group.find(t.id).parent_id
    assert_equal 2, VueScaffold::Permission.where(group_id: [ s.id, t.id ]).count
    assert_equal 1, VueScaffold::Membership.where(group_id: t.id).count
  end

  test 'uniqueness enforced only by validations is respected too' do
    sign_in(data.admin)
    temp = user('temp')
    audit = delete_record('/en/users', temp)
    user('temp2', email: 'temp@example.org')
    recover('/en/users', audit)                                                  # (emails aren't unique: a contact address)
    assert_equal 2, VueScaffold::User.where(email: 'temp@example.org').count

    top = data[:top]
    grant = VueScaffold::Permission.create!(group: top, name: 'comment', item_type: 'Project', permissible_self: true) # item_id NULL: the index does not catch it
    audit = delete_record('/en/permissions', grant)
    VueScaffold::Permission.create!(group: top, name: 'comment', item_type: 'Project', permissible_self: true)
    assert_match(/already been taken/, notice(recover('/en/permissions', audit)))
    assert_equal 1, VueScaffold::Permission.where(group: top, name: 'comment', item_type: 'Project', item_id: nil).count
  end

  test 'a record whose parent no longer exists is reported, not an error' do
    group = VueScaffold::Group.create!(name: 'G', parent: data[:group])
    grant = VueScaffold::Permission.create!(group: group, name: 'read', item: data[:project], permissible_self: true)
    sign_in(data.admin)
    audit = delete_record('/en/permissions', grant)
    VueScaffold::Group.where(id: group.id).delete_all
    result = recover('/en/permissions', audit)
    assert_equal 200, result.status
    assert_match(/no longer exists/, notice(result))
    assert_equal 'deleted', audit.reload.event
  end

  test 'in a batch, what can be recovered is, and the rest is reported' do
    sign_in(data.admin)
    elsewhere = delete_record('/en/projects', Project.create!(name: 'Vostok'))
    taken = delete_record('/en/tasks', data[:task])
    Task.create!(project: data[:project], name: 'Launch')
    other = Task.create!(project: data[:project], name: 'Splashdown')
    other_audit = delete_record('/en/tasks', other)
    result = recover('/en/tasks', taken, other_audit)
    assert Task.exists?(other.id)
    assert_match(/Could not recover 'Launch/, notice(result))
    assert_equal 'recovered', other_audit.reload.event
    assert_equal 'deleted', taken.reload.event
    assert_equal 'deleted', elsewhere.reload.event # untouched: another model
  end

  test 'users see, recover and expunge only deleted records they may' do
    sign_in(data.admin)
    mine = delete_record('/en/tasks', data[:task])
    theirs = delete_record('/en/tasks', data[:other_task])
    history = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: data[:project].id).where.not(event: 'deleted').first
    as(data.member) # recycle/recover/expunge on Apollo's tasks only
    listed = items(scaffold(:get, '/en/tasks/recycle_list')).map { |row| row['id'] }
    assert_includes listed, mine.id
    assert_not_includes listed, theirs.id
    assert_equal 404, scaffold(:get, "/en/tasks/#{theirs.id}/recycle_show").status
    assert_equal 404, recover('/en/tasks', theirs).status
    assert_equal 404, scaffold(:delete, "/en/tasks/#{theirs.id}/recycle_expunge").status
    assert_equal 404, scaffold(:delete, "/en/tasks/#{history.id}/recycle_expunge").status # not a deleted task at all
    assert_equal history.event, history.reload.event
    assert_equal 'deleted', theirs.reload.event
    assert_equal 200, recover('/en/tasks', mine).status
    assert Task.exists?(data[:task].id)
  end

  test 'managers see deleted memberships of the groups they manage only' do
    data[:membership].update!(role: 1)
    agent = user('agent')
    in_team = VueScaffold::Membership.create!(group: data[:group], user: agent, enabled: true)
    outside = VueScaffold::Membership.create!(group: data[:other_group], user: agent, enabled: true)
    sign_in(data.admin)
    a1 = delete_record('/en/memberships', in_team)
    a2 = delete_record('/en/memberships', outside)
    as(data.member)
    listed = items(scaffold(:get, '/en/memberships/recycle_list')).map { |row| row['id'] }
    assert_includes listed, a1.id
    assert_not_includes listed, a2.id
    assert_equal 404, recover('/en/memberships', a2).status
    assert_not VueScaffold::Membership.exists?(outside.id)
  end

  test "the bin counts what was deleted along with each record, also where column hooks read live tables" do
    project = data[:other_project]                    # Gemini: Orbit, plus one more task and a note
    Task.create!(project: project, name: 'Dock')
    VueScaffold::Comment.create!(user: data.admin, commentable: project, text: 'Gemini note')
    project.update!(budget: 5)                        # history: created, updated
    sign_in(data.admin)
    audit = delete_record('/en/projects', project.reload)
    list = scaffold(:get, '/en/projects/recycle_list').body['_scaffold_']
    assert_includes list.dig('config', 'list', 'columns').map(&:to_s), 'tasks'
    row = list['items'].find { |i| i['id'] == audit.id }
    assert_equal [ 2, 1, 7 ], [ row.dig('tasks', 'value'), row.dig('notes', 'value'), row.dig('permissions', 'value') ] # 7: the teams' grants on it
    assert_equal VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: project.id).count, row.dig('audits', 'value')
    panel = scaffold(:get, "/en/projects/#{audit.id}/recycle_show").body['_panel_']
    assert_equal [], panel['groups'] # as the record's Properties (the client's panel needs them)
    shown = panel['components'].to_h { |c| [ c['column'], c['value'] ] }
    assert_equal 2, shown['tasks'] # (Project's show view has no notes)
    assert_includes scaffold(:get, '/en/tasks/recycle_list').body.dig('_scaffold_', 'config', 'list', 'columns').map(&:to_s), 'project' # the parent's name stays
  end

  test "a column hook that changes the record it's given doesn't make a row unrecoverable" do
    Project.const_set(:ScaffoldColumns, Module.new do
      def project_name_column(record, config)
        record.name.concat(' ⚠') # changes the record's own name, as a careless hook might
        { 'style' => nil, 'value' => record.name }
      end
    end)
    Project.validates :name, format: { without: /⚠/ } # so that the changed name is invalid
    sign_in(data.admin)
    audit = delete_record('/en/projects', Project.create!(name: 'Vostok'))
    row = items(scaffold(:get, '/en/projects/recycle_list')).find { |i| i['id'] == audit.id }
    assert_equal true, row.dig('_actions_', 'recover')
  ensure
    Project.send(:remove_const, :ScaffoldColumns) if Project.const_defined?(:ScaffoldColumns, false)
    Project.clear_validators!
    Project.validates :name, presence: true, uniqueness: true
  end

  test "a user's Permissions count: the enabled grants they hold, live and in the bin (groups still there)" do
    one = VueScaffold::Group.create!(name: 'One', enabled: true)
    two = VueScaffold::Group.create!(name: 'Two', enabled: true)
    off = VueScaffold::Group.create!(name: 'Off', enabled: false)
    [ one, two, off ].each { |g| 2.times { |i| g.permissions.create!(name: 'read', item_type: %w[Project Task][i], permissible_self: true, enabled: true) } }
    one.permissions.create!(name: 'update', item_type: 'Project', permissible_self: true, enabled: false)    # disabled: not held
    pat = user('pat')
    VueScaffold::Membership.create!(user: pat, group: one, enabled: true)
    VueScaffold::Membership.create!(user: pat, group: two, enabled: false)                                    # disabled membership: not held
    VueScaffold::Membership.create!(user: pat, group: off, enabled: true)                                     # disabled group: not held
    sign_in(data.admin)
    row = items(scaffold(:get, '/en/users', { _pagination_: { size: 100 } })).find { |r| r['id'] == pat.id }
    assert_equal 2, row.dig('permissions', 'value')
    assert_equal 2, pat.permissions.count
    assert_equal 2, row.dig('memberships', 'value')                            # enabled memberships (Off's: enabled, its group not)
    show = scaffold(:get, "/en/users/#{pat.id}").body.dig('_panel_', 'components')
    assert_equal [ 2, 2 ], %w[memberships permissions].map { |c| show.find { |x| x['column'] == c }['value'] }
    groups = items(scaffold(:get, '/en/groups', { _pagination_: { size: 100 } }))
    two_row = groups.find { |r| r['id'] == two.id }
    assert_equal [ 0, 2 ], [ two_row.dig('memberships', 'value'), two_row.dig('permissions', 'value') ] # (its only membership: disabled)
    assert_equal 2, groups.find { |r| r['id'] == one.id }.dig('permissions', 'value') # (its disabled grant: not counted)
    assert_equal 200, scaffold(:delete, "/en/users/#{pat.id}", { lock_version: pat.reload.lock_version }).status
    entry = VueScaffold::Audit.unscoped.find_by!(item_type: 'VueScaffold::User', item_id: pat.id, event: 'deleted')
    count = -> { items(scaffold(:get, '/en/users/recycle_list')).find { |r| r['id'] == entry.id }.dig('permissions', 'value') }
    assert_equal 2, count.()                                                    # as recovering them would give back
    assert_equal 2, items(scaffold(:get, '/en/users/recycle_list')).find { |r| r['id'] == entry.id }.dig('memberships', 'value')
    details = scaffold(:get, "/en/users/#{entry.id}/recycle_show").body.dig('_panel_', 'components')
    assert_equal [ 2, 2 ], %w[memberships permissions].map { |c| details.find { |x| x['column'] == c }['value'] }
    one.destroy!
    assert_equal 0, count.()                                                    # the group gone: nothing
  end
end
