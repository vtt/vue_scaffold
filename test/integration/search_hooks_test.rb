require 'test_helper'

# A column the model searches itself, in Ruby (vs_search_<column>(query,
# condition, user:)): for what search_sql can't say, the person searching
# above all. And a polymorphic belongs_to searched by a search_sql of its
# own (a subquery: there is no one table to join). Links (test/dummy) have
# a target, a project or a task.
class SearchHooksTest < ScaffoldTestCase
  def with_links_config(extra)
    original = Link.method(:vs_config)
    Link.define_singleton_method(:vs_config) { original.call.deep_merge(extra) }
    VueScaffold::Model.clear_configs
    yield
  ensure
    Link.singleton_class.send(:remove_method, :vs_config)
    Link.define_singleton_method(:vs_config, original)
    VueScaffold::Model.clear_configs
  end

  def with_search_hook(name, hook)
    Link.define_singleton_method(name, &hook)
    VueScaffold::Model.clear_configs
    yield
  ensure
    Link.singleton_class.send(:remove_method, name)
    VueScaffold::Model.clear_configs
  end

  def search(by, operator, value1 = '')
    params = { _searching_: { text: '', columns: { by => { 'operator' => operator, 'value1' => value1, 'value2' => '' } } } }
    items(scaffold(:get, '/en/links', params)).map { |i| i.dig('name', 'value') }.sort
  end

  setup do
    Link.create!(target: data[:project], name: 'admin')
    Link.create!(target: data[:project], name: 'member')
    Link.create!(target: data[:other_project], name: 'nobody')
  end

  test "a search-only column the model searches itself, given the person searching: a search column (no search_sql), labeled, applied" do
    seen = []
    hook = lambda do |query, condition, user:|
      seen << condition
      condition['value1'] == 'yes' ? query.where(name: user.login) : query
    end
    with_search_hook(:vs_search_mine, hook) do
      with_links_config(search: { optional_columns: [ :mine ] }) do
        config = Link.vs_normalized_config
        assert_includes config['search']['optional_columns'], 'mine'
        assert_equal 'Mine', config.dig('columns', 'mine', 'label')
        sign_in(data.admin)
        assert_equal %w[admin], search('mine', 'eq', 'yes')                          # (an admin reads every link: narrowed to their own)
        assert_equal({ 'operator' => 'eq', 'value1' => 'yes', 'value2' => '' }, seen.last)
        assert_equal %w[admin member nobody], search('mine', 'eq', 'no')
        sign_in(data.member)
        assert_equal %w[member], search('mine', 'eq', 'yes') # (each their own)
      end
    end
  end

  test "a list column with a search hook and no search_sql: a search column by default, the hook in place of any search_sql" do
    with_search_hook(:vs_search_name, ->(query, condition, user:) { query.where(name: condition['value1'].reverse) }) do
      assert_includes Link.vs_normalized_config['search']['columns'], 'name'
      sign_in(data.admin)
      assert_equal %w[admin], search('name', 'eq', 'nimda') # (the hook's, not name = 'nimda')
    end
  end

  test "a hidden column's hook is never asked (as a search_sql: its values would show)" do
    called = false
    readable = Link.method(:authorized_column_for?)
    Link.define_singleton_method(:authorized_column_for?) { |user, permission = 'read', col| col.to_s == 'mine' ? false : readable.(user, permission, col) }
    with_search_hook(:vs_search_mine, lambda { |query, _condition, user:| called = true; query.none }) do
      with_links_config(search: { optional_columns: [ :mine ] }) do
        sign_in(data.admin)
        assert_equal %w[admin member nobody], search('mine', 'eq', 'yes')
        assert_not called
      end
    end
  ensure
    Link.singleton_class.send(:remove_method, :authorized_column_for?)
  end

  test "a polymorphic belongs_to searched by its own search_sql (a subquery): no join, no EagerLoadPolymorphicError" do
    sql = "(SELECT projects.name FROM projects WHERE links.target_type = 'Project' AND projects.id = links.target_id)"
    with_links_config(columns: { target: { search_sql: sql } }) do
      sign_in(data.admin)
      assert_equal %w[admin member], search('target', 'eq', data[:project].name)
    end
  end
end
