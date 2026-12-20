require 'test_helper'

# A form's select of records (an association's, a polymorphic one's): all of
# them while they're few; more than config.select_limit, that many (by name),
# its search box asking the server for those matching, the current one
# always among them. Never their files; their links preloaded (polymorphic
# ones too). A refresh of some fields (_only_) builds those alone.
class FormSelectsTest < ScaffoldTestCase
  def field(result, column) = result.body.dig('_panel_', 'components').find { |c| c['column'] == column }
  def labels(component) = component.dig('options', 'select').map(&:last)

  setup do
    sign_in(data.admin)
    %w[Zeta Beta Gamma Delta Epsilon].each { |name| Project.create!(name: name) } # (and Apollo, Gemini: seven)
    @limit = VueScaffold.config.select_limit
  end

  teardown { VueScaffold.config.select_limit = @limit }

  test 'few: all of them, by name, nothing asked of the server' do
    project = field(scaffold(:get, '/en/tasks/new'), 'project')
    assert_equal %w[Apollo Beta Delta Epsilon Gamma Gemini Zeta], labels(project)
    assert_nil project.dig('options', 'remote')
  end

  test "few, from a model ordering its select itself (vs_select_order of its own): in that order, the database's, as a searched page" do
    Project.define_singleton_method(:vs_select_order) { Arel.sql('projects.name DESC') }
    assert VueScaffold::Model.own_select_order?(Project)
    assert_equal %w[Zeta Gemini Gamma Epsilon Delta Beta Apollo], labels(field(scaffold(:get, '/en/tasks/new'), 'project'))
  ensure
    Project.singleton_class.send(:remove_method, :vs_select_order)
    assert_not VueScaffold::Model.own_select_order?(Project)
  end

  test "more than the limit: the first by name, how many more; a search finds the rest, by the form's refresh of that field alone; the current one always there" do
    VueScaffold.config.select_limit = 3
    project = field(scaffold(:get, '/en/tasks/new'), 'project')
    assert_equal [ %w[Apollo Beta Delta], true, 4 ], [ labels(project), project.dig('options', 'remote'), project.dig('options', 'more') ]
    searched = scaffold(:get, '/en/tasks/new', { _refresh_: { project_id: { value: nil, search: 'et' } }.to_json, _only_: [ 'project' ].to_json })
    assert_equal %w[project], searched.body.dig('_panel_', 'components').map { |c| c['column'] } # (that field alone)
    assert_equal [ %w[Beta Zeta], 0 ], [ labels(field(searched, 'project')), field(searched, 'project').dig('options', 'more') ]
    zeta = Project.find_by!(name: 'Zeta')
    task = Task.create!(name: 'Far one', project: zeta)
    edit = field(scaffold(:get, "/en/tasks/#{task.id}/edit"), 'project')
    assert_includes labels(edit), 'Zeta'                                                  # (past the first three: there anyway)
    assert_equal zeta.id, edit['value']
    by_id = scaffold(:get, '/en/tasks/new', { _refresh_: { project_id: { search: zeta.id } }.to_json, _only_: [ 'project' ].to_json })
    assert_equal %w[Zeta], labels(field(by_id, 'project'))                                # (an id: that one)
  end

  test 'Show more: the next page, from where the last ended, of the search too; the current one on the first page only' do
    VueScaffold.config.select_limit = 3
    page = ->(params) { field(scaffold(:get, '/en/tasks/new', { _refresh_: { project_id: params }.to_json, _only_: [ 'project' ].to_json }), 'project') }
    first = page.({ value: nil })
    assert_equal [ %w[Apollo Beta Delta], 4, 3, 3 ], [ labels(first), first.dig('options', 'more'), first.dig('options', 'next_offset'), first.dig('options', 'page_size') ]
    second = page.({ value: nil, offset: 3 })
    assert_equal [ %w[Epsilon Gamma Gemini], 1, 6 ], [ labels(second), second.dig('options', 'more'), second.dig('options', 'next_offset') ]
    last = page.({ value: nil, offset: 6 })
    assert_equal [ %w[Zeta], 0 ], [ labels(last), last.dig('options', 'more') ]
    zeta = Project.find_by!(name: 'Zeta').id
    assert_equal %w[Zeta Apollo Beta Delta], labels(page.({ value: zeta }))              # (the current one first, then the first page)
    assert_equal %w[Epsilon Gamma Gemini], labels(page.({ value: zeta, offset: 3 }))     # (not again)
    VueScaffold.config.select_limit = 1
    assert_equal [ %w[Zeta], 0 ], labels(page.({ value: nil, search: 'et', offset: 1 })).then { |l| [ l, page.({ value: nil, search: 'et', offset: 1 }).dig('options', 'more') ] } # (the search's second page)
  end

  test "a polymorphic one's records labelled by their model (memberships, permissions, translations): by the label shown, a to z, as the database orders it" do
    %w[zed ann].each { |login| VueScaffold::Membership.create!(user: GemData.user(login), group: data.records[:other_group], enabled: true) } # (more than one: their order to check)
    [ VueScaffold::Membership, VueScaffold::Permission, VueScaffold::Translation ].each do |model|
      labels = model.to_label(data.admin, nil, nil, 50).map(&:last)
      assert_operator labels.size, :>, 1, model.name
      in_order = ActiveRecord::Base.connection.select_values(ActiveRecord::Base.sanitize_sql([ 'SELECT x FROM unnest(ARRAY[?]::text[]) x ORDER BY x', labels ]))
      assert_equal in_order, labels, model.name
    end
  end

  test "a polymorphic one's records: limited and searched alike" do
    VueScaffold.config.select_limit = 2
    item = ->(params) { field(scaffold(:get, '/en/permissions/new', { _refresh_: params.to_json, _only_: [ 'item' ].to_json }), 'item') }
    first = item.({ item_type: { value: 'Project' } })
    assert_equal [ %w[Apollo Beta], 5 ], [ labels(first), first.dig('options', 'more') ]
    assert_equal %w[Gamma], labels(item.({ item_type: { value: 'Project' }, item_id: { search: 'gam' } }))
  end

  test "a polymorphic one's types: scaffolded models only, never an app's internal one (rules of its own, no screen)" do
    Object.const_set(:InternalNote, Class.new(ApplicationRecord) { self.table_name = 'projects'; include VueScaffold::Authorizable })
    assert InternalNote.reflect_on_association(:permissions)                              # (permissions could point at it)
    types = field(scaffold(:get, '/en/permissions/new'), 'item_type').dig('options', 'select').map(&:first)
    assert_includes types, 'Project'
    assert_not_includes types, 'InternalNote'
    assert_equal [], field(scaffold(:get, '/en/permissions/new', { _refresh_: { item_type: { value: 'InternalNote' } }.to_json }), 'item').dig('options', 'select') # (nor its records)
  ensure
    Object.send(:remove_const, :InternalNote) if Object.const_defined?(:InternalNote)
  end

  test 'never their files; their links preloaded, polymorphic ones too: one query each, not one a record' do
    Project.update_all(brief: 'x' * 1000)
    sql = []
    counting = ->(*, payload) { sql << payload[:sql] unless payload[:name] == 'SCHEMA' }
    ActiveSupport::Notifications.subscribed(counting, 'sql.active_record') { scaffold(:get, '/en/tasks/new') }
    projects = sql.grep(/FROM "projects"/)
    assert projects.any?
    assert projects.none? { |q| q.include?('"brief"') || q.match?(/"projects"\.\*/) }, projects.join("\n")
    Project.where.not(name: 'Apollo').find_each { |project| %w[read update create].each { |name| VueScaffold::Permission.create!(group: data[:group], item: project, name: name) } }
    handler = VueScaffold::Handler.new(model: Task, action: 'new', params: ActionController::Parameters.new({}), session: {}, path: '/en/tasks/new', verb: 'GET', user: data.admin, current_user: data.admin)
    sql.clear
    rows = ActiveSupport::Notifications.subscribed(counting, 'sql.active_record') { handler.send(:select_labels, VueScaffold::Permission, VueScaffold::Permission.unscoped, 'id') }
    assert_operator rows.size, :>=, 18
    assert_operator sql.size, :<=, 6, sql.join("\n")                                      # (the permissions; their groups, the groups' parents; their items, a kind each: not one a record)
  end
end
