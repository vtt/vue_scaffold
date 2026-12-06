require 'test_helper'

# The hardening items of the final security audit (section C): none gave
# anyone more than their grants; each closes a way they could have.
class HardeningTest < ScaffoldTestCase
  test "each site admin has their own cached rights: another admin's groups are never theirs" do
    first = data.admin
    second = user('second-admin', admin: true)
    VueScaffold::Membership.create!(user: second, group: data[:group], enabled: true)
    assert_not_equal first.authorization_cache_key, second.authorization_cache_key
    assert_not_includes first.reload.group_ids, data[:group].id                    # (cached for the first admin)
    assert_includes second.reload.group_ids, data[:group].id                        # the second admin's own, not the first's
  end

  test 'simulating a user, the model-level rules answer for that user, not the admin' do
    admin = data.admin
    admin.simulated_user = data.member
    assert_not Project.authorized_for?(admin, 'serialize')                        # the member holds no serialize
    assert Project.authorized_for?(admin, 'read')
    assert_not data[:membership].authorized_for?(admin, 'delete')                 # (the member manages no membership)
  ensure
    data.admin.simulated_user = nil
  end

  test "within a request, the narrowed user (menus, help) never reuses the full user's answers" do
    VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.member) do
      Thread.current[:request_cache] ||= {}
      ids = [ data[:project].id ]
      assert data[:project].authorized_for?(data.member, 'read', constraints: ids)
      narrowed = VueScaffold::RoleScope.new(data.member, VueScaffold::Membership::ADMIN) # (the member administers nothing)
      assert_not data[:project].authorized_for?(narrowed, 'read', constraints: ids)
    end
  end

  test 'New is not offered below a record where a grant denies creating' do
    project = data[:project]
    data[:group].permissions.find_or_initialize_by(name: 'create', item_type: 'Project', item_id: project.id).update!(permissible_self: false, permissible_descendants: true, enabled: true)
    bump(data.member)
    assert project.authorized_for?(data.member.reload, 'create')
    elsewhere = VueScaffold::Group.create!(name: 'Deniers', enabled: true)
    VueScaffold::Membership.create!(user: data.member, group: elsewhere, enabled: true)
    elsewhere.permissions.create!(name: 'create', item: project, permissible_self: false, permissible_descendants: false, enabled: true) # a deny
    bump(data.member)
    assert_not project.authorized_for?(data.member.reload, 'create')
  end

  test "a polymorphic link to a record the user can't read sends neither its name nor its screen" do
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)                 # the member administers Apollo's team
    child = VueScaffold::Group.create!(name: 'Apollo: support', parent: data[:group], enabled: true)
    grant = VueScaffold::Permission.create!(group: child, name: 'read', item: data[:other_project], permissible_self: true, enabled: true) # (by a site admin)
    sign_in(data.member)
    row = items(scaffold(:get, '/en/permissions', { _pagination_: { size: 100 } })).find { |r| r['id'] == grant.id }
    assert row
    assert_nil row.dig('item', 'value')
    assert_nil row.dig('_routes_', 'item')
  end

  test "\"still used by\" names the records only to whoever may list them" do
    gemini = data[:other_project]
    Badge.create!(name: 'Probe', project_id: gemini.id)                            # (a foreign key that restricts; no association declared)
    VueScaffold::Permission.where(item_type: 'Project', item_id: gemini.id).delete_all
    group = VueScaffold::Group.create!(name: 'Deleters', enabled: true)
    VueScaffold::Membership.create!(user: data.member, group: group, enabled: true)
    %w[read delete].each { |name| group.permissions.create!(name: name, item_type: 'Project', permissible_self: true, permissible_descendants: true, enabled: true) }
    bump(data.member)
    sign_in(data.member)
    text = scaffold(:delete, "/en/projects/#{gemini.id}", { lock_version: gemini.reload.lock_version }).body.to_json
    assert_match(/other records/, text)
    assert_no_match(/badges/i, text)
    as(data.admin)
    assert_match(/badges/i, scaffold(:delete, "/en/projects/#{gemini.id}", { lock_version: gemini.reload.lock_version }).body.to_json)
  end

  test 'a column rule on an association covers its foreign key, and the other way round: read and write' do
    member_id = data.member.id
    Task.define_singleton_method(:authorized_column_for?) do |user, permission = 'read', col|
      return false if col.to_s == 'project' && VueScaffold.principal(user).try(:id) == member_id
      super(user, permission, col)
    end
    VueScaffold::Model.clear_configs
    target = Project.create!(name: 'Apollo II')                                     # a project they may place tasks in: only the column rule in the way
    data[:group].permissions.where(item_type: 'Project', item_id: data[:project].id).each { |p| p.dup.tap { |copy| copy.item_id = target.id }.save! }
    bump(data.member)
    assert_not Task.new.authorized_column_for?(data.member, 'read', 'project')
    sign_in(data.member)
    list = scaffold(:get, '/en/tasks')
    assert_not_includes list.body.dig('_scaffold_', 'config', 'list', 'columns'), 'project'
    task = data[:task]
    scaffold(:put, "/en/tasks/#{task.id}", { name: task.name, project_id: target.id, lock_version: task.lock_version })
    assert_equal data[:project].id, task.reload.project_id                          # (the key not taken: refused or left out)
    VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.member) do
      assert_raises(VueScaffold::WriteRefused) { Task.find(task.id).update!(project_id: target.id) }
    end
    Task.singleton_class.send(:remove_method, :authorized_column_for?)
    VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.member) do
      assert Task.find(task.id).update!(project_id: target.id)                      # (without the rule: allowed, so the rule refused it)
    end
  ensure
    Task.singleton_class.send(:remove_method, :authorized_column_for?) if Task.singleton_methods(false).include?(:authorized_column_for?)
    VueScaffold::Model.clear_configs
  end

  test "the gem's own controllers check the origin themselves, whatever the app's base controller does" do
    [ VueScaffold::SessionsController, VueScaffold::SerializationController, VueScaffold::AttachmentsController, VueScaffold::LoginsController ].each do |controller|
      assert_includes controller.ancestors, VueScaffold::OriginCheck, controller.name
    end
  end

  test "a restore leaves out a belongs_to whose rule names the association, and puts back the rest" do
    member_id = data.member.id
    Task.define_singleton_method(:authorized_column_for?) do |user, permission = 'read', col|
      return false if col.to_s == 'project' && permission.to_s == 'update' && VueScaffold.principal(user).try(:id) == member_id
      super(user, permission, col)
    end
    VueScaffold::Model.clear_configs
    target = Project.create!(name: 'Apollo II')
    data[:group].permissions.where(item_type: 'Project', item_id: data[:project].id).each { |p| p.dup.tap { |c| c.item_id = target.id }.save! }
    bump(data.member)
    task = data[:task]
    version = VueScaffold::Audit.unscoped.where(item_type: 'Task', item_id: task.id, event: 'created').first
    task.update!(name: 'Launch v2', project_id: target.id)                      # (an admin's change: another name, another project)
    assert_not_includes VueScaffold::Audit.restorable_columns(data.member.reload, Task), 'project_id'
    sign_in(data.member)
    result = scaffold(:put, "/en/audits/#{version.id}/restore", { _nesting_: { parent: 'Task', parent_id: task.id, association: 'audits' } })
    assert_equal 200, result.status
    task.reload
    assert_equal 'Launch', task.name                                            # the name put back
    assert_equal target.id, task.project_id                                     # the project left as it is
  ensure
    Task.singleton_class.send(:remove_method, :authorized_column_for?) if Task.singleton_methods(false).include?(:authorized_column_for?)
    VueScaffold::Model.clear_configs
  end

  test 'a menu links a path of this site or a web address: never /\\host, //host, spaces or control characters' do
    [ '/en/projects', 'https://example.com/x?a=1', 'vue_scaffold_root_path', '' ].each { |link| assert VueScaffold::Menu.new(name: 'm', link: link).link_safe?, link }
    [ '//evil.example', '/\\evil.example', "/\tevil.example", "/\nx", 'javascript:alert(1)', '/a b', 'https://evil.example/a\\b' ].each do |link|
      assert_not VueScaffold::Menu.new(name: 'm', link: link).link_safe?, link.inspect
    end
  end
end
