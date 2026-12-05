require 'test_helper'

# What a user may not read stays out of every answer: hidden columns (never
# sent, searched or sorted by, the recycle bin included) and the names of
# records they can't read (recycle bin, restore preview). From the security
# audit of the Anonymous group work.
class HiddenValuesTest < ScaffoldTestCase
  def entries(record) = VueScaffold::Audit.unscoped.where(item_type: record.class.name, item_id: record.id).order(:created_at)

  test "the restore preview doesn't name records the user can't read" do
    open_to_visitors(Task)                                                     # tasks, not projects
    task = data[:task]
    task.update!(project: data[:other_project])
    created = entries(task).where(event: 'created').first
    result = visit(:put, "/en/audits/#{created.id}/restore", { _nesting_: { parent: 'Task', parent_id: task.id, association: 'audits' }, _preview_: true })
    text = result.body.dig('_preview_', 'text').to_s
    assert_match(/<td>Project<\/td>/, text)
    assert_no_match(/Apollo|Gemini/, text)
  end

  test "the recycle bin neither sends nor searches a column the user can't read" do
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)            # a group admin: manages users, not the admin flag
    user('boss', admin: true).destroy!
    user('plain').destroy!
    sign_in(data.member)
    rows = items(scaffold(:get, '/en/users/recycle_list'))
    assert_equal 2, rows.size
    rows.each { |row| assert_not row.key?('admin') }
    searched = items(scaffold(:get, '/en/users/recycle_list', { _searching_: { columns: { 'admin' => { operator: 'equals', value1: 'true' } }, text: '' } }))
    assert_equal 2, searched.size                                              # the condition ignored: no oracle
    sorted = scaffold(:get, '/en/users/recycle_list', { _sorting_: { '_order_' => [ 'admin' ], 'admin' => 'sort-up' }.to_json })
    assert_equal 200, sorted.status
  end

  test "lists don't search or sort by a column the user can't read" do
    member_id = data.member.id
    Project.define_singleton_method(:authorized_column_for?) do |user, permission = 'read', col|
      return false if col.to_s == 'name' && VueScaffold.principal(user).try(:id) == member_id
      super(user, permission, col)
    end
    VueScaffold::Model.clear_configs
    sign_in(data.member)
    total = ->(text) { scaffold(:get, '/en/projects', { _searching_: { columns: {}, text: text } }).body.dig('_scaffold_', 'pagination', 'total') }
    assert_equal total.('Apol'), total.('Zzzq')                                # the hidden name never matched
    assert_equal 200, scaffold(:get, '/en/projects', { _sorting_: { '_order_' => [ 'name' ], 'name' => 'sort-up' }.to_json }).status
  ensure
    Project.singleton_class.send(:remove_method, :authorized_column_for?) if Project.singleton_methods(false).include?(:authorized_column_for?)
    VueScaffold::Model.clear_configs
  end

  test "the recycle bin doesn't name records the user can't read" do
    open_to_visitors(Task)
    data[:other_task].destroy!
    row = items(visit(:get, '/en/tasks/recycle_list')).first
    assert_nil row.dig('project', 'value')
    show = visit(:get, "/en/tasks/#{row['id']}/recycle_show")
    project = show.body.dig('_panel_', 'components').find { |c| c['column'] == 'project' }
    assert_nil project&.dig('value')
  end

  test "an audit entry pointing at one gone answers not found, not an error" do
    entry = entries(data[:project]).first
    entry.update_columns(data: entry.data.merge('audit_id' => SecureRandom.uuid))
    sign_in(data.admin)
    assert_equal 404, scaffold(:get, "/en/audits/#{entry.id}/details").status
  end

  test "Help's home page follows its access level like every page" do
    VueScaffold::Group.ensure_anonymous!
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'help', enabled: true)
    home = VueScaffold::Help.create!(name: 'home', title: 'Staff home', content: '<p>internal</p>')   # access 0, no grants
    assert_empty visit(:get, '/en/helps/0/fetch').body['content'].to_s
    home.update!(access: VueScaffold::Visibility::EVERYONE)
    assert_match(/internal/, visit(:get, '/en/helps/0/fetch').body['content'].to_s)
  end

  test "Properties hides a column the model's own rule hides (a class rule, no record rule)" do
    member_id = data.member.id
    Project.define_singleton_method(:authorized_column_for?) do |user, permission = 'read', col|
      return false if col.to_s == 'budget' && VueScaffold.principal(user).try(:id) == member_id
      super(user, permission, col)
    end
    data[:project].update!(budget: 4242)
    VueScaffold::Model.clear_configs
    sign_in(data.member)
    assert_not items(scaffold(:get, '/en/projects')).first.key?('budget')
    components = scaffold(:get, "/en/projects/#{data[:project].id}").body.dig('_panel_', 'components')
    assert components.any?
    assert_nil components.find { |c| c['column'] == 'budget' }
    assert_not data[:project].authorized_column_for?(data.member, 'read', 'budget') # (a record asks its model)
  ensure
    Project.singleton_class.send(:remove_method, :authorized_column_for?) if Project.singleton_methods(false).include?(:authorized_column_for?)
    VueScaffold::Model.clear_configs
  end

  test "the recycle bin sends no Notes count without the comment permission" do
    3.times { |i| VueScaffold::Comment.create!(user: data.admin, commentable: data[:other_project], text: "secret #{i}") }
    VueScaffold::Permission.where(item_type: 'Project', item_id: data[:other_project].id).delete_all
    sign_in(data.admin)
    assert_equal 200, scaffold(:delete, "/en/projects/#{data[:other_project].id}", { lock_version: data[:other_project].reload.lock_version }).status
    audit = VueScaffold::Audit.unscoped.find_by!(item_type: 'Project', item_id: data[:other_project].id, event: 'deleted')
    reset!
    group = VueScaffold::Group.create!(name: 'Recyclers', enabled: true)
    VueScaffold::Membership.create!(user: data.member, group: group, enabled: true)
    %w[read recycle].each { |name| VueScaffold::Permission.create!(group: group, name: name, item_type: 'Project', permissible_self: true, permissible_descendants: true, enabled: true) }
    bump(data.member)
    sign_in(data.member)
    row = items(scaffold(:get, '/en/projects/recycle_list')).find { |i| i['id'] == audit.id }
    assert row
    assert_not row.key?('notes')
    components = scaffold(:get, "/en/projects/#{audit.id}/recycle_show").body.dig('_panel_', 'components')
    assert_nil components.find { |c| c['column'] == 'notes' }
  end

  test "sorting by a to-many column counts only the children the user may read" do
    data[:group].permissions.create!(name: 'read', item: data[:other_project], permissible_self: true, permissible_descendants: false, enabled: true)
    2.times { |i| Task.create!(project: data[:other_project], name: "Hidden #{i}") }
    bump(data.member)
    sign_in(data.member)
    %w[sort-up sort-down].each do |direction|
      rows = items(scaffold(:get, '/en/projects', { _sorting_: { '_order_' => [ 'tasks' ], 'tasks' => direction } }))
      counts = rows.map { |r| r.dig('tasks', 'value') }
      assert_equal (direction == 'sort-up' ? counts.sort.reverse : counts.sort), counts, direction # (ordered by what it shows)
      assert_equal 0, rows.find { |r| r.dig('name', 'value') == 'Gemini' }.dig('tasks', 'value')
    end
  end

  test "sorting by a parent's name doesn't order by the names of parents the user can't read" do
    zeta = Project.create!(name: 'Zeta')
    aardvark = Project.create!(name: 'Aardvark')
    first = Task.create!(project: zeta, name: 'z-task')    # (created first: first among equals)
    second = Task.create!(project: aardvark, name: 'a-task')
    [ first, second ].each { |t| data[:group].permissions.create!(name: 'read', item: t, permissible_self: true, permissible_descendants: false, enabled: true) }
    bump(data.member)
    sign_in(data.member)
    %w[sort-up sort-down].each do |direction|
      names = items(scaffold(:get, '/en/tasks', { _sorting_: { '_order_' => [ 'project' ], 'project' => direction } })).map { |r| r.dig('name', 'value') }
      assert names.index('z-task') < names.index('a-task'), direction # (Zeta, Aardvark unread: equals)
    end
  end
end
