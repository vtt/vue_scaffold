require 'test_helper'

# What a user may not touch below a record stays out of their reach through
# it: a delete or an import doesn't write children of a model without rules
# (site admins only), and a refusal names a child only to whoever may read
# it. From the final security audit.
class AdminOnlyChildrenTest < ScaffoldTestCase
  def project = data[:project]

  # Task, for these tests: a model without rules (site admins only)
  def with_admin_only_tasks
    original = VueScaffold.method(:unruled_model?)
    VueScaffold.define_singleton_method(:unruled_model?) { |model| model == Task || original.call(model) }
    yield
  ensure
    VueScaffold.define_singleton_method(:unruled_model?, original)
  end

  def project_rights(*names, on: Project)
    group = VueScaffold::Group.create!(name: 'Deleters', enabled: true)
    VueScaffold::Membership.create!(user: data.member, group: group, enabled: true)
    names.each { |name| VueScaffold::Permission.create!(group: group, name: name, item_type: 'Project', permissible_self: true, permissible_descendants: true, enabled: true) }
    bump(data.member)
  end

  test "a user's delete doesn't take admin-only children with it" do
    gemini = data[:other_project]
    VueScaffold::Permission.where(item_type: 'Project', item_id: gemini.id).delete_all # (nothing else in the way)
    project_rights('read', 'delete')
    with_admin_only_tasks do
      sign_in(data.member)
      result = scaffold(:delete, "/en/projects/#{gemini.id}", { lock_version: gemini.reload.lock_version })
      assert_match(/Task/, result.body.dig('_message_', 'text').to_s)
      assert Project.exists?(gemini.id)
      assert Task.exists?(data[:other_task].id)
    end
    assert_equal 200, scaffold(:delete, "/en/projects/#{gemini.id}", { lock_version: gemini.reload.lock_version }).status # (tasks the user's: they go with it)
    assert_not Task.exists?(data[:other_task].id)
  end

  test "a user's import doesn't write admin-only children, even from a site admin's file" do
    with_admin_only_tasks do
      %w[serialize deserialize].each { |name| data[:group].permissions.create!(name: name, item: project, permissible_self: true, permissible_descendants: true) }
      bump(data.member)
      sign_in(data.admin)
      get "/en/projects/#{project.id}/serialize"
      admin_file = response.body
      assert unseal(admin_file)['records'].first.dig('_children_', 'tasks').any?
      VueScaffold::Audit.disable { Task.where(id: data[:task].id).update_all(name: 'admin changed') }
      as(data.member)
      body = import_file('/en/projects/deserialize_overwrite', admin_file)
      assert_equal 'is-danger', body.dig('_message_', 'css_class')
      assert_match(/site admins/, body.dig('_message_', 'text').to_s)
      assert_equal 'admin changed', data[:task].reload.name
      as(data.admin)
      assert_equal 'is-success', import_file('/en/projects/deserialize_overwrite', admin_file).dig('_message_', 'css_class') # (a site admin's: everything)
      assert_equal 'Launch', data[:task].reload.name
    end
  end

  test "a refused delete names a child the user can't read by its model only" do
    VueScaffold::Comment.create!(user: data.admin, commentable: data[:other_project], text: 'SECRET merger')
    VueScaffold::Permission.where(item_type: 'Project', item_id: data[:other_project].id).delete_all
    project_rights('read', 'delete')
    sign_in(data.member)
    result = scaffold(:delete, "/en/projects/#{data[:other_project].id}", { lock_version: data[:other_project].reload.lock_version })
    assert Project.exists?(data[:other_project].id)
    assert_equal 'is-danger', result.body.dig('_message_', 'css_class')
    assert_no_match(/SECRET/, result.body.to_json)
    assert_match(/Note|Comment/, result.body.to_json)
  end

  test "a refused recovery names a child the user can't read by its model only" do
    VueScaffold::Comment.create!(user: data.admin, commentable: data[:other_project], text: 'SECRET merger')
    VueScaffold::Permission.where(item_type: 'Project', item_id: data[:other_project].id).delete_all
    sign_in(data.admin)
    assert_equal 200, scaffold(:delete, "/en/projects/#{data[:other_project].id}", { lock_version: data[:other_project].reload.lock_version }).status
    audit = VueScaffold::Audit.unscoped.find_by!(item_type: 'Project', item_id: data[:other_project].id, event: 'deleted')
    reset!
    project_rights('read', 'recycle', 'recover')
    sign_in(data.member)
    result = scaffold(:post, "/en/projects/#{audit.id}/recycle_recover", {})
    assert_not Project.exists?(data[:other_project].id)
    assert_no_match(/SECRET/, result.body.to_json)
    assert_match(/Note|Comment/, result.body.to_json)
  end
end
