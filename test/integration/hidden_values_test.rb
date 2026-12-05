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
end
