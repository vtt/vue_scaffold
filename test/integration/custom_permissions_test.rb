require 'test_helper'

# Permissions are plain names: besides the built-in CRUD and recycle-bin
# ones, an app grants its own (here "archive") and checks them like any
# other; a custom action that declares permission: is authorized by it.
class CustomPermissionsTest < ScaffoldTestCase
  setup do
    @previous_permissions = VueScaffold.config.permissions
    declared = Task.vs_config.deep_stringify_keys.deep_merge('actions' => { 'archive' => { 'type' => 'member', 'permission' => 'archive', 'label' => 'Archive' } })
    Task.singleton_class.alias_method(:original_vs_config, :vs_config)
    Task.define_singleton_method(:vs_config) { declared }
    VueScaffold.config.cache.clear
    VueScaffold::Model.clear_configs
  end

  teardown do
    Task.singleton_class.alias_method(:vs_config, :original_vs_config)
    Task.singleton_class.remove_method(:original_vs_config)
    VueScaffold.config.permissions = @previous_permissions
    VueScaffold.config.cache.clear
    VueScaffold::Model.clear_configs
  end

  def grant_archive_on_project
    data[:group].permissions.create!(name: 'archive', item: data[:project], permissible_self: false, permissible_descendants: true)
    bump(data.member)
    VueScaffold.config.cache.clear
  end

  test 'any name is a permission; authorized_for? checks it like the built-in ones' do
    task = data[:task]
    assert_not task.authorized_for?(data.member, 'archive')
    grant_archive_on_project
    assert task.reload.authorized_for?(data.member.reload, 'archive') # granted on the project, for what is below it
    assert task.authorized_for?(data.admin, 'archive')                # admins: everything
  end

  test 'an action declaring permission: is authorized by it, per row and for the menu' do
    assert Task.respond_to?(:archive_authorized_for?)
    assert_not Task.archive_authorized_for?(data.member, data[:task])
    grant_archive_on_project
    assert Task.archive_authorized_for?(data.member.reload, data[:task].reload)

    sign_in(data.member)
    row = items(scaffold(:get, '/en/tasks')).find { |i| i['id'] == data[:task].id }
    assert_equal true, row['_actions_']['archive']
  end

  test 'without the permission anywhere, the action is left out of the menu' do
    sign_in(data.member)
    assert_not scaffold(:get, '/en/tasks').body.dig('_scaffold_', 'config', 'actions').key?('archive')
    as(data.admin)
    assert scaffold(:get, '/en/tasks').body.dig('_scaffold_', 'config', 'actions').key?('archive')
  end

  test 'the Permissions screen offers built-in, configured and declared names' do
    VueScaffold.config.permissions = %w[publish]
    names = VueScaffold::Models::Permission.names
    assert_includes names, 'read'      # built-in
    assert_includes names, 'publish'   # config.permissions
    assert_includes names, 'archive'   # declared by Task's action
    sign_in(data.admin)
    select = scaffold(:get, '/en/permissions/new').body['_panel_']['components'].find { |c| c['column'] == 'name' }
    assert_includes select['options']['select'].keys, 'publish'
  end

  test 'an action with its own method keeps its own rule' do
    # Task's complete declares permission: 'update' and defines complete_authorized_for?
    assert_equal Task.method(:complete_authorized_for?).owner, Task.singleton_class
  end
end
