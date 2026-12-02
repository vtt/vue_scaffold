require 'test_helper'

# Records what the scaffold returns for create/update/delete (single and
# batch), optimistic-locking conflicts, the recycle bin, nested lists and the
# custom actions, and checks the resulting database state.
#   SNAPSHOT_UPDATE=1 bin/test test/integration/scaffold_write_test.rb   # re-record after an intended change
class ScaffoldWriteTest < ScaffoldTestCase
  include ActiveJob::TestHelper

  def projects = '/en/projects'
  def tasks = '/en/tasks'

  test 'project lifecycle as admin' do
    sign_in(data.admin)
    dir = 'write/projects/admin'

    assert_scaffold_snapshot "#{dir}/create_invalid", scaffold(:post, projects, { name: '' })
    assert_scaffold_snapshot "#{dir}/create", scaffold(:post, projects, { name: 'Mercury', budget: 10, starts_on: '2026-02-01', active: true })
    created = Project.find_by!(name: 'Mercury')
    assert_equal [ 10, Date.new(2026, 2, 1) ], [ created.budget, created.starts_on ]

    assert_scaffold_snapshot "#{dir}/update", scaffold(:put, "#{projects}/#{created.id}", { budget: 7, lock_version: created.lock_version })
    assert_equal 7, created.reload.budget
    assert_scaffold_snapshot "#{dir}/update_stale", scaffold(:put, "#{projects}/#{created.id}", { budget: 9, lock_version: created.lock_version - 1 })
    assert_equal 7, created.reload.budget

    assert_scaffold_snapshot "#{dir}/destroy_stale", scaffold(:delete, "#{projects}/#{created.id}", { lock_version: created.lock_version - 1 })
    assert Project.exists?(created.id)
    assert_scaffold_snapshot "#{dir}/destroy", scaffold(:delete, "#{projects}/#{created.id}", { lock_version: created.lock_version })
    refute Project.exists?(created.id)

    recycle = scaffold(:get, "#{projects}/recycle_list")
    assert_scaffold_snapshot "#{dir}/recycle_list_after_destroy", recycle
    audit_id = items(recycle).dig(0, 'id')
    assert audit_id, 'the deleted project should be in the recycle bin'
    assert_scaffold_snapshot "#{dir}/recycle_show", scaffold(:get, "#{projects}/#{audit_id}/recycle_show")
    assert_scaffold_snapshot "#{dir}/recycle_recover", scaffold(:post, "#{projects}/#{audit_id}/recycle_recover")
    assert Project.exists?(name: 'Mercury')
    assert_scaffold_snapshot "#{dir}/index_after_recover", scaffold(:get, projects)
  end

  test 'batch update and delete as admin' do
    sign_in(data.admin)
    dir = 'write/projects/admin'
    a, b = data[:project], data[:other_project]
    batch = [ a, b ].map { |p| { id: p.id, lock_version: p.lock_version, label: p.to_label } }

    assert_scaffold_snapshot "#{dir}/batch_edit", scaffold(:get, "#{projects}/0/edit", { _batch_: true })
    assert_scaffold_snapshot "#{dir}/batch_update", scaffold(:put, "#{projects}/0", { _batch_: batch, budget: 3 })
    assert_equal [ 3, 3 ], [ a.reload.budget, b.reload.budget ]

    stale = [ { id: a.id, lock_version: a.lock_version - 1, label: a.to_label } ]
    assert_scaffold_snapshot "#{dir}/batch_update_stale", scaffold(:put, "#{projects}/0", { _batch_: stale, budget: 4 })
    assert_equal 3, a.reload.budget

    entries = [ data[:task], Task.create!(project: a, name: 'Splashdown') ]
    assert_scaffold_snapshot 'write/tasks/admin/batch_destroy', scaffold(:delete, "#{tasks}/0", { _batch_: entries.map { |e| { id: e.id, lock_version: e.lock_version, label: e.to_label } } })
    refute Task.where(id: entries.map(&:id)).exists?
  end

  test 'member writes stay inside their project' do
    sign_in(data.member)
    dir = 'write/tasks/member'

    assert_scaffold_snapshot "#{dir}/create_in_own_project", scaffold(:post, tasks, { project_id: data[:project].id, name: 'Dock' })

    own = data[:task]
    assert_scaffold_snapshot "#{dir}/update_own", scaffold(:put, "#{tasks}/#{own.id}", { name: 'Launch 2', lock_version: own.lock_version })
    other = data[:other_task]
    assert_scaffold_snapshot "#{dir}/update_other", scaffold(:put, "#{tasks}/#{other.id}", { name: 'Hijacked', lock_version: other.lock_version })
    refute_equal 'Hijacked', other.reload.name
    assert_scaffold_snapshot "#{dir}/destroy_other", scaffold(:delete, "#{tasks}/#{other.id}", { lock_version: other.lock_version })
    assert Task.exists?(other.id)

    assert_scaffold_snapshot 'write/projects/member/update_own_project', scaffold(:put, "#{projects}/#{data[:project].id}", { budget: 8, lock_version: data[:project].lock_version })
    assert_scaffold_snapshot 'write/users/member/create', scaffold(:post, '/en/users', { login: 'intruder', name: 'Intruder', email: 'intruder@example.org', password: 'whatever-1' })
    refute VueScaffold::User.exists?(login: 'intruder')
  end

  # A new or moved record must be allowed under its parent: a permission on a
  # parent reaches children only through its descendants flag, and a record
  # without a parent needs admin or a model-wide (item_id nil) self grant.
  test 'a member cannot place records in another project' do
    sign_in(data.member)
    dir = 'write/placement/member'
    other = data[:other_project]

    assert_scaffold_snapshot "#{dir}/create_task_in_other_project", scaffold(:post, tasks, { project_id: other.id, name: 'Sneak' })
    refute Task.exists?(project_id: other.id, name: 'Sneak')

    own = data[:task]
    assert_scaffold_snapshot "#{dir}/move_task_to_other_project", scaffold(:put, "#{tasks}/#{own.id}", { project_id: other.id, lock_version: own.lock_version })
    assert_equal data[:project].id, own.reload.project_id

    assert_scaffold_snapshot "#{dir}/create_task_without_project", scaffold(:post, tasks, { name: 'Loose' })
    refute Task.exists?(name: 'Loose')
  end

  test 'records without a parent need admin or a model-wide grant' do
    dir = 'write/placement'
    top = data[:top]
    %w[read create].each { |name| top.permissions.create!(name: name, item_type: 'Task', item_id: nil, permissible_self: true, enabled: true) }
    operator = user('operator')
    VueScaffold::Membership.create!(user: operator, group: top, enabled: true)

    sign_in(operator)
    assert_scaffold_snapshot "#{dir}/model_wide/create_task_without_project", scaffold(:post, tasks, { name: 'Loose A' })
    assert Task.exists?(name: 'Loose A', project_id: nil)

    as(data.admin)
    assert_scaffold_snapshot "#{dir}/admin/create_task_without_project", scaffold(:post, tasks, { name: 'Loose B' })
    assert Task.exists?(name: 'Loose B', project_id: nil)
  end

  test 'nested lists and form refresh' do
    sign_in(data.admin)
    dir = 'write/nesting/admin'
    nesting = { parent: 'Project', parent_id: data[:project].id, association: 'tasks' }

    assert_scaffold_snapshot "#{dir}/project_tasks_index", scaffold(:get, tasks, { _nesting_: nesting })
    assert_scaffold_snapshot "#{dir}/project_tasks_new", scaffold(:get, "#{tasks}/new", { _nesting_: nesting })
    assert_scaffold_snapshot "#{dir}/task_new_refresh", scaffold(:get, "#{tasks}/new", { _refresh_: { project_id: { value: data[:project].id } } })
    assert_scaffold_snapshot "#{dir}/bad_nesting_parent", scaffold(:get, tasks, { _nesting_: nesting.merge(parent: 'NoSuchModel') })
  end

  test 'custom actions' do
    sign_in(data.admin)
    member = data.member

    assert_scaffold_snapshot 'write/custom/users_profile', scaffold(:get, '/en/users/profile')
    token = scaffold(:get, "/en/users/#{member.id}/api_token")
    assert_equal 50, member.reload.tokens['api'].length
    token.body['_message_']['text'] = token.body['_message_']['text'].sub(member.tokens['api'], '<api-token>')
    assert_scaffold_snapshot 'write/custom/users_api_token', token

    assert_scaffold_snapshot 'write/custom/groups_add_user_form', scaffold(:get, "/en/groups/#{data[:group].id}/add_user")
    assert_scaffold_snapshot 'write/custom/groups_add_user', scaffold(:post, "/en/groups/#{data[:group].id}/add_user", { user_id: data.admin.id })
    assert VueScaffold::Membership.exists?(group_id: data[:group].id, user_id: data.admin.id)

    assert_equal 405, scaffold(:get, "/en/memberships/#{data[:membership].id}/approve").status # HTML-only, stays on HTTP
    assert_scaffold_snapshot 'write/custom/helps_fetch', scaffold(:get, '/en/helps/0/fetch')
    audit = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: data[:project].id).order(:created_at).first
    assert_scaffold_snapshot 'write/custom/audits_details', scaffold(:get, "/en/audits/#{audit.id}/details")
    assert_scaffold_snapshot 'write/custom/configurations_clear_cache', scaffold(:get, '/en/configurations/clear_cache')
    assert_scaffold_snapshot 'write/custom/tasks_complete', scaffold(:put, "/en/tasks/#{data[:task].id}/complete")
    assert data[:task].reload.done

    get '/en/translations/download' # browser download (HTML request), not a scaffold JSON call
    assert_response :ok
    assert_match(/\A---\n/, response.body)

    assert_scaffold_snapshot 'write/custom/users_simulate', scaffold(:get, "/en/users/#{member.id}/simulate")
    assert_scaffold_snapshot 'write/custom/users_profile_while_simulating', scaffold(:get, '/en/users/profile')
  end
end
