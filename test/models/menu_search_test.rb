require 'test_helper'

# A menu entry that opens a model's list already searched: its link carries
# the search ('Project?active=true'), declared as vs_config menu: search:
# (d.scaffold's shape) or typed on the Menus screen; restored at boot with
# the link; its URL carries it as the client sends it (_searching_), so it's
# another page than the same list unsearched.
class MenuSearchTest < ActiveSupport::TestCase
  setup { VueScaffold.config.cache.clear }

  def menu(name) = VueScaffold::Menu.unscoped.find_by!(name: name)

  # Project's menus, with a searched entry beside its list's
  def declaring(search, name: 'work.projects.active')
    original = Project.method(:vs_config)
    own = original.call
    Project.define_singleton_method(:vs_config) do
      own.merge(menu: own[:menu] + [ { name: name, parent: 'work', label: 'Active projects', order: 20, search: search }.compact ])
    end
    yield
  ensure
    Project.define_singleton_method(:vs_config, original)
  end

  test 'declared: its link carries the search; its URL opens the list searched; a second boot changes nothing' do
    declaring({ active: true, name: 'Alpha' }) do
      assert_includes VueScaffold::Menus.sync!, 'work.projects.active'
      entry = menu('work.projects.active')
      assert_equal 'Project?active=true&name=Alpha', entry.link
      expected = { 'active' => { 'operator' => 'eq', 'value1' => 'true' }, 'name' => { 'operator' => 'eq', 'value1' => 'Alpha' } }
      assert_equal expected, entry.search_columns
      path, query = entry.url.split('?', 2)
      assert_equal menu('work.projects').url, path, 'the same list'
      assert_equal({ 'columns' => expected }, JSON.parse(Rack::Utils.parse_query(query)['_searching_']))
      assert_not_equal menu('work.projects').url, entry.url, 'another page than the list unsearched'
      assert_equal [ Project, nil ], entry.target, 'shown as the model allows, as any entry for it'
      assert_equal [], VueScaffold::Menus.sync!
    end
  end

  test 'its search is restored at boot with the link, its label kept; declared without, it goes' do
    declaring({ active: true }) do
      VueScaffold::Menus.sync!
      entry = menu('work.projects.active')
      entry.update!(label: 'Live ones', link: 'Project?name=Beta')
      assert_equal [ 'work.projects.active' ], VueScaffold::Menus.sync!
      assert_equal [ 'Project?active=true', 'Live ones' ], [ entry.reload.link, entry.label ]
    end
    declaring(nil) do
      assert_equal [ 'work.projects.active' ], VueScaffold::Menus.sync!
      assert_equal 'Project', menu('work.projects.active').link
      assert_equal menu('work.projects').url, menu('work.projects.active').url
    end
  end

  test "operators as the advanced search has them, in the link's query; a search that is not one is left out with a warning" do
    declaring({ budget: { operator: 'range', value1: 10, value2: 99 } }) do
      VueScaffold::Menus.sync!
      entry = menu('work.projects.active')
      assert_equal 'Project?budget[operator]=range&budget[value1]=10&budget[value2]=99', Rack::Utils.unescape(entry.link)
      assert_equal({ 'budget' => { 'operator' => 'range', 'value1' => '10', 'value2' => '99' } }, entry.search_columns)
    end
    VueScaffold::Menu.unscoped.where(name: 'work.projects.active').delete_all
    declaring({ name: %w[a b] }) do
      VueScaffold::Menus.sync!
      assert_equal 'Project', menu('work.projects.active').link, 'the entry kept, opening the list as it is'
    end
  end

  test 'typed on the Menus screen: a search a model list can take, else refused' do
    entry = menu('work.projects')
    entry.update!(link: 'Project?active=true&budget[operator]=gt&budget[value1]=5')
    assert_equal({ 'active' => { 'operator' => 'eq', 'value1' => 'true' }, 'budget' => { 'operator' => 'gt', 'value1' => '5' } }, entry.reload.search_columns)
    [ 'Project?', 'Project?name[]=a&name[]=b', 'Project?name[op]=eq', 'VueScaffold::Translation#download?name=x', 'Nothing?name=x' ].each do |link|
      assert_not menu('work.projects').update(link: link), "#{link}: refused"
    end
    assert menu('work.projects').update(link: '/en/projects?anything=goes'), 'a path of this site: a URL as ever'
    assert_nil menu('work.projects').search_columns
  end
end
