require 'test_helper'

# Menus declared by the models (vs_config menu:) are created when missing and
# get their parent and link back at boot; what users edit otherwise stays.
class MenusSyncTest < ActiveSupport::TestCase
  setup { VueScaffold.config.cache.clear }

  def menu(name) = VueScaffold::Menu.unscoped.find_by!(name: name)

  test 'the database already has every declared menu' do
    assert_equal [], VueScaffold::Menus.sync!
    assert_equal 'Project', menu('work.projects').link
    assert_equal menu('work').id, menu('work.projects').parent_id
    assert_equal 'VueScaffold::Translation#download', menu('maintenance.i18n.translations.download').link
  end

  test 'label, order and icon edits are kept; parent and link are restored' do
    projects = menu('work.projects')
    projects.update!(label: 'All projects', order: 5, icon: 'fa-globe', parent_id: menu('security').id, link: 'VueScaffold::Group')
    assert_equal [ 'work.projects' ], VueScaffold::Menus.sync!
    projects.reload
    assert_equal [ 'All projects', 5, 'fa-globe' ], [ projects.label, projects.order, projects.icon ]
    assert_equal menu('work').id, projects.parent_id
    assert_equal 'Project', projects.link
  end

  test 'a translation key declared since is filled in; one someone set stays' do
    users = menu('security.users')
    users.update!(i18n: nil) # (declared after the menu was created)
    assert_equal [ 'security.users' ], VueScaffold::Menus.sync!
    assert_equal 'activerecord.models.user,2', users.reload.i18n
    users.update!(i18n: 'our.own.key')
    assert_equal [], VueScaffold::Menus.sync!
    assert_equal 'our.own.key', users.reload.i18n
  end

  # Found in postgrid: five replication pages each declared their parent menu
  # with itself as its link; every boot rewrote it five times (five audits,
  # with replication on sent to every node).
  test 'a menu declared by several models: the first is kept, and a boot changes nothing' do
    models = [ Project, VueScaffold::Group ]
    assert models.all? { |m| VueScaffold::Paths.registry.values.include?(m) }
    originals = models.to_h { |m| [ m, m.method(:vs_config) ] }
    models.each do |m|
      own = originals[m].call
      m.define_singleton_method(:vs_config) { own.merge(menu: Array.wrap(own[:menu]) + [ { name: 'work', label: 'Work' } ]) }
    end
    begin
      works = VueScaffold::Menus.definitions.select { |d| d.name == 'work' }
      assert_equal 1, works.size
      VueScaffold::Menus.sync!
      assert_equal [], VueScaffold::Menus.sync!, 'a second boot changes nothing'
      assert_equal works.first.link, menu('work').link
    ensure
      originals.each { |m, original| m.define_singleton_method(:vs_config, original) }
    end
  end

  test 'a deleted menu comes back with its children' do
    menu('work').destroy!
    assert_not VueScaffold::Menu.unscoped.exists?(name: 'work.tasks')
    created = VueScaffold::Menus.sync!
    assert_includes created, 'work'
    assert_includes created, 'work.tasks'
    assert_equal menu('work').id, menu('work.tasks').parent_id
    assert_equal [ 'Tasks', 20, 'fa-list-check' ], [ menu('work.tasks').label, menu('work.tasks').order, menu('work.tasks').icon ]
  end

  test 'a menu whose parent does not exist goes to the top level until it does' do
    reports = VueScaffold::Menus::Definition.new(model: Project, name: 'reports.projects', parent: 'reports', link: 'Project', attributes: { label: 'Project report' })
    original = VueScaffold::Menus.method(:definitions)
    VueScaffold::Menus.define_singleton_method(:definitions) { [ reports ] }
    begin
      assert_equal [ 'reports.projects' ], VueScaffold::Menus.sync!
      assert_nil menu('reports.projects').parent_id
      assert_equal [], VueScaffold::Menus.sync!                      # still no parent: stays put
      VueScaffold::Menu.create!(name: 'reports', label: 'Reports', link: '/')     # created by hand
      assert_equal [ 'reports.projects' ], VueScaffold::Menus.sync!  # next boot
      assert_equal menu('reports').id, menu('reports.projects').parent_id
    ensure
      VueScaffold::Menus.define_singleton_method(:definitions, original)
    end
  end

  test 'menus created by hand are left alone' do
    custom = VueScaffold::Menu.create!(name: 'custom.reports', label: 'Reports', link: 'https://reports.example.org', parent_id: menu('work').id)
    own = VueScaffold::Menu.create!(name: 'custom.projects', label: 'My projects', link: 'Project', parent_id: nil)
    assert_equal [], VueScaffold::Menus.sync!
    assert_equal [ menu('work').id, 'https://reports.example.org' ], [ custom.reload.parent_id, custom.link ]
    assert_nil own.reload.parent_id
  end

  test 'menu declarations stay out of the scaffold config sent to clients' do
    assert Project.vs_config.key?(:menu)
    assert_not Project.vs_normalized_config.key?('menu')
  end
end
