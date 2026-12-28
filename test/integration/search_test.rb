require 'test_helper'

# Advanced and text search return the right records for every kind of column.
class SearchTest < ScaffoldTestCase
  setup { sign_in(data.admin) }

  def ids(path, columns: {}, text: '')
    result = scaffold(:get, path, { _searching_: { columns: columns, text: text }, _pagination_: { size: 100 } })
    assert_equal 200, result.status, "search #{path} #{columns} #{text.inspect}"
    items(result).map { |row| row['id'] }
  end

  def condition(operator, value1 = '', value2 = '') = { operator: operator, value1: value1, value2: value2 }

  test 'integer columns search as numbers' do
    data[:project].update!(budget: 7500)
    data[:other_project].update!(budget: 9000)
    assert_equal [ data[:project].id ], ids('/en/projects', columns: { budget: condition('between', '7000', '8000') })
    assert_equal [ data[:other_project].id ], ids('/en/projects', columns: { budget: condition('gt', '8000') })
    assert_equal ids('/en/projects').sort, ids('/en/projects', columns: { budget: condition('gt', 'abc') }).sort # not a number: no condition
    assert_equal 'number', Project.vs_normalized_config['columns']['budget']['search_ui'].to_s
  end

  test 'a duration column (seconds) searches by hours:minutes:seconds' do
    declared = Project.vs_config.deep_stringify_keys.deep_merge('columns' => { 'budget' => { 'search_ui' => 'duration' } })
    Project.singleton_class.alias_method(:original_vs_config, :vs_config)
    Project.define_singleton_method(:vs_config) { declared }
    VueScaffold::Model.clear_configs
    data[:project].update!(budget: 5400)        # 1:30:00
    data[:other_project].update!(budget: 9000)  # 2:30:00
    assert_equal [ data[:project].id ], ids('/en/projects', columns: { budget: condition('between', '1:0:0', '2:0:0') })
    assert_equal [ data[:other_project].id ], ids('/en/projects', columns: { budget: condition('gt', '1:30:0') })
    assert_equal [ data[:project].id ], ids('/en/projects', columns: { budget: condition('eq', '5400') }) # seconds work too
    assert_equal ids('/en/projects').sort, ids('/en/projects', columns: { budget: condition('gt', '1:x:0') }).sort # not a duration: no condition
  ensure
    Project.singleton_class.alias_method(:vs_config, :original_vs_config)
    Project.singleton_class.remove_method(:original_vs_config)
    VueScaffold::Model.clear_configs
  end

  test 'dates search as dates' do
    data[:project].update!(starts_on: Date.new(2026, 3, 1))
    assert_equal [ data[:project].id ], ids('/en/projects', columns: { starts_on: condition('eq', '2026-03-01') })
    assert_empty ids('/en/projects', columns: { starts_on: condition('lt', '2026-03-01') })
  end

  test '"not equals" and "not contains" keep records without a value' do
    VueScaffold::Group.unscoped.update_all(description: nil)
    tagged = VueScaffold::Group.unscoped.first
    tagged.update!(description: 'internal')
    others = VueScaffold::Group.unscoped.where.not(id: tagged.id).ids.sort
    assert_equal others, ids('/en/groups', columns: { description: condition('not_equals', 'internal') }).sort
    assert_equal others, ids('/en/groups', columns: { description: condition('not_contains', 'intern') }).sort
    assert_equal [ tagged.id ], ids('/en/groups', columns: { description: condition('contains', 'TERN') })
  end

  test 'percent and underscore in search text are literal' do
    odd = user('odd_one')
    assert_equal [ odd.id ], ids('/en/users', text: '_')
    assert_empty ids('/en/users', text: '%')
  end

  test 'searching for an empty association finds records without one' do
    loose = Task.create!(name: 'Unassigned', project: nil)
    assert_equal [ loose.id ], ids('/en/tasks', columns: { project: condition('is_null') })
    assert_equal [ data[:task].id, data[:other_task].id ].sort, ids('/en/tasks', columns: { project: condition('is_not_null') }).sort
    assert_equal [ data[:task].id ], ids('/en/tasks', columns: { project: condition('contains', 'apol') })
  end

  test 'searching a has-many association lists each record once' do
    Task.create!(project: data[:project], name: 'alpha')
    Task.create!(project: data[:project], name: 'alphabet')
    result = scaffold(:get, '/en/projects', { _searching_: { columns: { tasks: condition('contains', 'alpha') }, text: '' } })
    assert_equal [ data[:project].id ], items(result).map { |row| row['id'] }
    assert_equal 1, result.body.dig('_scaffold_', 'pagination', 'total')
  end

  test 'a has-many association: any child matches; its negations none; empty, no child; a child the user may not read never matches' do
    project = data[:project]
    Task.create!(project: project, name: 'alpha')
    bare = Project.create!(name: 'Bare')
    search = ->(c) { ids('/en/projects', columns: { tasks: c }) }
    assert_includes search.(condition('contains', 'alpha')), project.id
    assert_not_includes search.(condition('not_contains', 'alpha')), project.id                   # (one matches: not "none")
    assert_includes search.(condition('not_contains', 'alpha')), bare.id
    assert_includes search.(condition('is_null')), bare.id
    assert_not_includes search.(condition('is_null')), project.id
    assert_includes search.(condition('is_not_null')), project.id
    Task.create!(project: project, name: 'zebra-secret')
    reader = VueScaffold::User.create!(login: 'peeker', name: 'Peeker', email: 'peeker@example.org', password: GemData::PASSWORD, enabled: true)
    group = VueScaffold::Group.create!(name: 'Peekers')
    VueScaffold::Membership.create!(user: reader, group: group, enabled: true)
    VueScaffold::Permission.create!(group: group, item: project, name: 'read', permissible_self: true, permissible_descendants: false) # (the project, not its tasks)
    VueScaffold::Permission.create!(group: group, item: data[:task], name: 'read', permissible_self: true, permissible_descendants: false) if data[:task].project_id == project.id
    sign_in(reader.reload)
    assert_empty search.(condition('contains', 'zebra'))                                          # (not readable: never a match)
    assert_equal [ project.id ], search.(condition('not_contains', 'zebra'))
  end

  test 'a has-many column: searched by how many (a number; none, any) and by their names (its search_sql), both' do
    assert_equal [ 'count', true ], Project.vs_normalized_config['columns']['tasks'].values_at('search_ui', 'search_names').then { |ui, names| [ ui.to_s, names ] }
    bare = Project.create!(name: 'Bare')
    busy = Project.create!(name: 'Busy')
    Task.create!(project: busy, name: 'paint the fence')
    Task.create!(project: busy, name: 'mow')
    search = ->(op, value = '') { ids('/en/projects', columns: { tasks: condition(op, value) }) }
    assert_includes search.('eq', '0'), bare.id
    assert_not_includes search.('eq', '0'), busy.id
    assert_includes search.('gte', '2'), busy.id
    assert_not_includes search.('gt', '2'), busy.id
    assert_includes search.('is_null'), bare.id                                         # (none)
    assert_not_includes search.('is_not_null'), bare.id                                 # (any)
    assert_equal [ busy.id ], search.('contains', 'fence')                              # (by their names, as before)
  end

  test "a tree's children (its own table) searched by their names: the parent of a match, never the match itself" do
    declared = VueScaffold::Group.vs_config.deep_stringify_keys.deep_merge('columns' => { 'children' => { 'search_sql' => 'groups.name' } }, 'search' => { 'optional_columns' => [ 'children' ] })
    VueScaffold::Group.singleton_class.alias_method(:original_vs_config, :vs_config)
    VueScaffold::Group.define_singleton_method(:vs_config) { declared }
    VueScaffold::Model.clear_configs
    parent = VueScaffold::Group.create!(name: 'Mail: parent.example')
    VueScaffold::Group.create!(name: 'Mail: delaware.example', parent: parent)
    lonely = VueScaffold::Group.create!(name: 'Mail: lonely.example')
    search = ->(op, value = '') { ids(VueScaffold::Group.vs_collection_path(locale: 'en'), columns: { children: condition(op, value) }) }
    assert_equal [ parent.id ], search.('contains', 'delaware')
    assert_not_includes search.('not_contains', 'delaware'), parent.id
    assert_includes search.('not_contains', 'delaware'), lonely.id
    assert_includes search.('is_not_null'), parent.id
    assert_not_includes search.('is_not_null'), lonely.id
    assert_includes search.('is_null'), lonely.id
  ensure
    VueScaffold::Group.singleton_class.alias_method(:vs_config, :original_vs_config)
    VueScaffold::Group.singleton_class.remove_method(:original_vs_config)
    VueScaffold::Model.clear_configs
  end

  test 'date-times: UTC values, the whole minute for "="' do
    task = data[:task]
    task.update_columns(due_at: Time.utc(2026, 5, 4, 3, 2, 41))
    minute = '2026-05-04T03:02:00.000Z' # what the client sends (UTC)
    assert_includes ids('/en/tasks', columns: { due_at: condition('eq', minute) }), task.id
    assert_includes ids('/en/tasks', columns: { due_at: condition('between', '2026-05-04T03:00:00.000Z', minute) }), task.id
    assert_not_includes ids('/en/tasks', columns: { due_at: condition('lt', minute) }), task.id
    assert_equal ids('/en/tasks').sort, ids('/en/tasks', columns: { due_at: condition('gt', 'not a date') }).sort
  end

  test 'array columns search their values' do
    assert_equal [ data[:task].id ], ids('/en/tasks', columns: { labels: condition('contains', 'urg') })
  end

  test 'text search matches across the configured columns, case-insensitively' do
    assert_equal [ data[:task].id ], ids('/en/tasks', text: 'LAUNCH')
    assert_includes ids('/en/tasks', text: 'Apollo'), data[:task].id # through the project association
  end

  def with_projects_config(extra)
    original = Project.method(:vs_config)
    Project.define_singleton_method(:vs_config) { original.call.deep_merge(extra) }
    VueScaffold::Model.clear_configs
    yield
  ensure
    Project.singleton_class.send(:remove_method, :vs_config)
    Project.define_singleton_method(:vs_config, original)
    VueScaffold::Model.clear_configs
  end

  def opened(columns = nil)
    params = { _pagination_: { size: 100 } }
    params[:_searching_] = { columns: columns, text: '' } if columns
    scaffold(:get, '/en/projects', params).body['_scaffold_']
  end

  # (found by the vpn app: a menu entry's devices?mine=yes showed Mine with no operator)
  test 'a checkbox or select column searched by eq or no operator (a menu\'s or dashboard\'s shorthand): Equals, as its form shows it, and found' do
    data[:project].update!(active: true)
    data[:other_project].update!(active: false)
    list = opened(active: { operator: 'eq', value1: 'true' })
    assert_equal 'equals', list.dig('searching', 'columns', 'active', 'operator')
    assert_equal [ data[:project].id ], list['items'].map { |row| row['id'] }
    list = opened(active: { value1: 'false' })
    assert_equal 'equals', list.dig('searching', 'columns', 'active', 'operator')
    assert_equal [ data[:other_project].id ], list['items'].map { |row| row['id'] }
    assert_equal 'not_equals', opened(active: { operator: 'not_equals', value1: 'true' }).dig('searching', 'columns', 'active', 'operator')
    assert_equal 'eq', opened(name: { operator: 'eq', value1: 'Apollo' }).dig('searching', 'columns', 'name', 'operator'), 'a text column keeps eq'

    with_projects_config(columns: { name: { search_ui: :select, options: { select: { 'Apollo' => 'Apollo', 'Gemini' => 'Gemini' } } } }) do
      list = opened(name: { operator: 'eq', value1: 'Gemini' })
      assert_equal 'equals', list.dig('searching', 'columns', 'name', 'operator')
      assert_equal [ data[:other_project].id ], list['items'].map { |row| row['id'] }
    end
  end

  test 'a default search written with eq on a checkbox column: shown as Equals' do
    data[:project].update!(active: true)
    data[:other_project].update!(active: false)
    with_projects_config(search: { defaults: { active: { operator: 'eq', value1: 'true' } } }) do
      list = opened
      assert_equal 'equals', list.dig('searching', 'columns', 'active', 'operator')
      assert_equal [ data[:project].id ], list['items'].map { |row| row['id'] }
    end
  end
end
