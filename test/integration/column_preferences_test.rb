require 'test_helper'
require 'csv'

# Hiding list columns from the column header's context menu: kept per model in
# the person's preferences (a visitor's in the session) and sent with the list.
class ColumnPreferencesTest < ScaffoldTestCase
  def hide(*columns) = scaffold(:put, '/en/projects/preferences', { hidden_columns: columns })

  test 'a user hides columns, kept in their preferences without an audit entry, and sent with the list' do
    sign_in(data.admin)
    entries = VueScaffold::Audit.unscoped.count
    lock = data.admin.reload.lock_version
    result = hide('budget', 'tasks', 'budget', 'secret', 'description') # repeats and columns not in the list are dropped
    assert_equal 200, result.status
    assert_equal({ 'hidden_columns' => %w[budget tasks] }, result.body['_preferences_'])
    assert_equal %w[budget tasks], data.admin.reload.data.dig('preferences', 'Project', 'hidden_columns')
    assert_equal [ entries, lock ], [ VueScaffold::Audit.unscoped.count, data.admin.lock_version ]
    assert_equal({ 'hidden_columns' => %w[budget tasks] }, scaffold(:get, '/en/projects').body.dig('_scaffold_', 'preferences'))

    assert_equal({}, hide.body['_preferences_']) # shown again
    assert_nil data.admin.reload.data.dig('preferences', 'Project')
  end

  def order(*columns) = scaffold(:put, '/en/projects/preferences', { column_order: columns })

  test 'a user orders the columns; the screen\'s own order (or none) clears it' do
    sign_in(data.admin)
    hide('budget')
    result = order('tasks', 'name', 'nope', 'tasks') # repeats and columns not in the list dropped
    assert_equal({ 'hidden_columns' => %w[budget], 'column_order' => %w[tasks name] }, result.body['_preferences_']) # hidden kept
    assert_equal %w[tasks name], data.admin.reload.data.dig('preferences', 'Project', 'column_order')
    assert_equal %w[tasks name], scaffold(:get, '/en/projects').body.dig('_scaffold_', 'preferences', 'column_order')
    assert_equal({ 'hidden_columns' => %w[budget] }, order('name', 'budget').body['_preferences_']) # the screen's order
    order('tasks')
    assert_equal({ 'hidden_columns' => %w[budget] }, order.body['_preferences_'])
    assert_equal({ 'column_order' => nil }, { 'column_order' => hide.body['_preferences_']['column_order'] })
  end

  test "the recycle bin's Deleted at can be hidden too (the bin shares the list's preferences)" do
    sign_in(data.admin)
    result = hide('deleted_at', 'budget')
    assert_equal({ 'hidden_columns' => %w[budget deleted_at] }, result.body['_preferences_'].transform_values(&:sort))
    bin = scaffold(:get, '/en/projects/recycle_list').body['_scaffold_']
    assert_includes bin['preferences']['hidden_columns'], 'deleted_at'
    assert_includes bin.dig('config', 'list', 'columns'), 'deleted_at' # (the client hides it)
  end

  test 'one column always stays' do
    sign_in(data.admin)
    columns = scaffold(:get, '/en/projects').body.dig('_scaffold_', 'config', 'list', 'columns')
    assert_equal 400, hide(*columns).status
    assert_equal 200, hide(*columns.drop(1)).status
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

  def preferences(path = '/en/projects') = scaffold(:get, path).body.dig('_scaffold_', 'preferences')

  test 'columns hidden by default (list: { hidden: }): theirs until they choose, in the list, the bin and Download CSV; the rows still carry them' do
    with_projects_config(list: { hidden: [ :budget ], csv: true }) do
      sign_in(data.admin)
      assert_equal({ 'hidden_columns' => %w[budget] }, preferences)
      assert_equal %w[budget], preferences('/en/projects/recycle_list')['hidden_columns']
      list = scaffold(:get, '/en/projects').body['_scaffold_']
      assert_includes list.dig('config', 'list', 'columns'), 'budget' # (in the Columns menu, to tick on)
      assert list['items'].all? { |item| item.key?('budget') }, 'the rows still carry it (the client hides it)'
      get '/en/projects/download_csv'
      assert_not_includes CSV.parse(response.body.dup.force_encoding('UTF-8').delete_prefix("\uFEFF")).first, 'Budget'
      assert_nil data.admin.reload.data.dig('preferences', 'Project'), 'nothing saved for them'
      # an order saved doesn't make the default theirs (a changed default still reaches them)
      assert_equal({ 'column_order' => %w[tasks name], 'hidden_columns' => %w[budget] }, order('tasks', 'name').body['_preferences_'])
      assert_equal({ 'column_order' => %w[tasks name] }, data.admin.reload.data.dig('preferences', 'Project'))
    end
  end

  test 'columns hidden by default: Show all columns, or ticking the last one on, is kept, the default never back; their own choice wins' do
    with_projects_config(list: { hidden: [ :budget, :tasks ] }) do
      sign_in(data.admin)
      assert_equal({ 'hidden_columns' => %w[tasks] }, hide('tasks').body['_preferences_']) # (Budget ticked on)
      assert_equal %w[tasks], preferences['hidden_columns']
      assert_equal({ 'hidden_columns' => [] }, hide.body['_preferences_']) # Show all columns
      assert_equal [], data.admin.reload.data.dig('preferences', 'Project', 'hidden_columns')
      assert_equal [], preferences['hidden_columns'], 'kept: the default not back'
      assert_equal %w[name], hide('name').body['_preferences_']['hidden_columns'] # (any of theirs)
    end
    assert_equal({}, hide.body['_preferences_'], 'without a default, none hidden is forgotten as before')
  end

  test 'a default hiding columns the person can\'t see is left at those they can, and never every one' do
    with_projects_config(list: { hidden: [ :budget ] }) do
      sign_in(data.admin)
      controller = VueScaffold::Handler.allocate
      config = Project.vs_normalized_config
      controller.instance_variable_set(:@config, config)
      controller.instance_variable_set(:@list_config, config.deep_dup.tap { |c| c['list']['columns'] = %w[name tasks] })
      assert_equal [], controller.send(:default_hidden_columns)
      controller.instance_variable_set(:@list_config, config.deep_dup.tap { |c| c['list']['columns'] = %w[budget] })
      assert_equal [], controller.send(:default_hidden_columns), 'one column always stays'
    end
  end

  test 'a default naming a column the list lacks, or every column, is refused' do
    with_projects_config(list: { hidden: [ :nope ] }) do
      assert_match(/not list columns: nope/, assert_raises(ArgumentError) { Project.vs_normalized_config }.message)
    end
    every = Project.vs_normalized_config['list']['columns']
    with_projects_config(list: { hidden: every }) do
      assert_match(/every list column/, assert_raises(ArgumentError) { Project.vs_normalized_config }.message)
    end
  end

  test 'only a PUT, by someone who may list the model' do
    sign_in(data.admin)
    assert_equal 404, scaffold(:get, '/en/projects/preferences').status
    sign_in(user('nobody'))
    assert_equal 403, hide('budget').status
  end

  test 'while simulating a user, the columns stay the signed-in admin\'s' do
    sign_in(data.admin)
    scaffold(:get, "/en/users/#{data.member.id}/simulate")
    hide('budget')
    assert_equal %w[budget], data.admin.reload.data.dig('preferences', 'Project', 'hidden_columns')
    assert_nil data.member.reload.data.dig('preferences', 'Project')
  end
end
