require 'test_helper'

# Every write during a request is authorized for the person signed in
# (VueScaffold::WriteGuard), and requests only ever set a form's own fields
# (Handler#form_fields): a form refresh can't reach association writers
# (group_ids=, membership_ids=) that write at once.
class WriteGuardTest < ScaffoldTestCase
  def as_member(&block) = VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.member, &block)

  def refresh_profile(values)
    scaffold(:get, "/en/users/#{data.member.id}/edit", { _refresh_: values.transform_values { |v| { value: v } }.to_json })
  end

  test "a form refresh sets only the form's fields, never an association" do
    boss = user('boss')
    theirs = VueScaffold::Membership.create!(user: boss, group: data[:other_group], role: VueScaffold::Membership::ADMIN, enabled: true)
    sign_in(data.member)
    assert_equal 200, refresh_profile(group_ids: [ data[:group].id, data[:top].id, data[:other_group].id ]).status
    assert_equal [ data[:group].id ], VueScaffold::Membership.where(user_id: data.member.id).pluck(:group_id) # joined nothing
    assert_equal 200, refresh_profile(membership_ids: [ data[:membership].id, theirs.id ]).status
    assert_equal [ boss.id, VueScaffold::Membership::ADMIN ], theirs.reload.values_at(:user_id, :role)      # still the boss's
    assert_equal 200, refresh_profile(membership_ids: []).status
    assert VueScaffold::Membership.exists?(data[:membership].id)                                          # nor left one
    name = refresh_profile(name: 'Renamed').body.dig('_panel_', 'components').find { |c| c['column'] == 'name' }
    assert_equal 'Renamed', name['value']                                                                 # its own fields: yes
    assert_equal 'Member', data.member.reload.name                                                        # (a refresh never saves)
  end

  test 'a write the user may not make is refused, wherever the code makes it' do
    boss = user('boss')
    theirs = VueScaffold::Membership.create!(user: boss, group: data[:other_group], role: VueScaffold::Membership::ADMIN, enabled: true)
    member = data.member
    as_member do
      assert_raises(VueScaffold::WriteRefused) { member.membership_ids = [ data[:membership].id, theirs.id ] }
      assert_raises(VueScaffold::WriteRefused) { member.update(admin: true) }               # a column only site admins write
      assert_raises(VueScaffold::WriteRefused) { data[:other_task].update(name: 'Mine') }    # another team's task
      assert_raises(VueScaffold::WriteRefused) { Task.find(data[:task].id).update(project: data[:other_project]) } # moved where they can't create
      assert_raises(VueScaffold::WriteRefused) { data[:other_task].destroy }
      assert member.reload.update(name: 'Renamed')                                          # their own: yes
      assert data[:task].update(name: 'Countdown')                                          # their team's task: yes
      VueScaffold.trusted_write { assert data[:other_task].update(name: 'By the platform') } # the platform's own writes
    end
    assert_equal boss.id, theirs.reload.user_id
    assert_not member.reload.admin
    assert_equal data[:project].id, data[:task].reload.project_id
  end

  test 'an action that writes what the user may not is refused, and what it wrote is rolled back' do
    kiosk = user('kiosk', immutable: true)
    sign_in(kiosk)
    assert_equal 403, scaffold(:post, "/en/users/#{kiosk.id}/api_token").status # its own record: site admins' only
    assert_nil kiosk.reload.tokens['api']
  end

  test "a batch authorizes each row before anything else: a row the user can't see never names itself" do
    sign_in(data.member)
    row = { id: data[:other_task].id, lock_version: data[:other_task].lock_version + 7, label: 'a guess' } # another team's task, a wrong version
    [ scaffold(:put, '/en/tasks/0', { _batch_: [ row ], priority: 3 }), scaffold(:delete, '/en/tasks/0', { _batch_: [ row ] }) ].each do |result|
      text = result.body.dig('_message_', 'text').to_s
      assert_includes text, 'a guess'                                     # the label sent back, "not found"
      assert_not_includes text, 'Orbit'                                    # (before: "Skipping 'Orbit': STALE RECORD")
    end
    assert_equal [ 'Orbit', nil ], data[:other_task].reload.values_at(:name, :priority)
  end

  test 'a batch skips each row whose write is refused, and saves the others' do
    dock = Task.create!(project: data[:project], name: 'Dock')
    # saving Launch also changes another team's task (code around the save,
    # not one of its callbacks): refused, so Launch is skipped
    Task.class_eval do
      def guard_test_side_write = (Task.unscoped.find(Thread.current[:guard_test_target]).update!(name: 'Hijacked') if Thread.current[:guard_test_row] == id)
      alias_method :guard_test_original_save, :save
      def save(...) = (guard_test_side_write; guard_test_original_save(...))
    end
    Thread.current[:guard_test_row] = data[:task].id
    Thread.current[:guard_test_target] = data[:other_task].id
    sign_in(data.member)
    rows = [ data[:task], dock ].map { |t| { id: t.id, lock_version: t.lock_version, label: t.to_label } }
    result = scaffold(:put, '/en/tasks/0', { _batch_: rows, priority: 3 })
    assert_equal 200, result.status
    assert_includes result.body.dig('_message_', 'text').to_s, 'Launch'
    assert_equal 3, dock.reload.priority                 # saved
    assert_equal 1, data[:task].reload.priority          # skipped, rolled back
    assert_equal 'Orbit', data[:other_task].reload.name  # the side write never happened
  ensure
    if Task.method_defined?(:guard_test_original_save)
      Task.class_eval { alias_method :save, :guard_test_original_save; remove_method :guard_test_original_save, :guard_test_side_write }
    end
    Thread.current[:guard_test_row] = Thread.current[:guard_test_target] = nil
  end

  test "a write rolled back with the action sends no after_commit; a part rolled back with requires_new is undone" do
    $guard_test_commits = []
    Task.define_method(:guard_test_commit) { $guard_test_commits << name }
    Task.after_commit :guard_test_commit
    as_admin = ->(&block) { VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.admin, &block) }
    as_admin.call do
      ActiveRecord::Base.transaction(requires_new: true) do # (as Handler#perform runs an action)
        Task.create!(project: data[:project], name: 'Refused later')
        raise ActiveRecord::Rollback                        # (a refused write later in the action)
      end
    end
    assert_empty $guard_test_commits                        # no live signal, cache bump or mail for it
    as_admin.call do
      ActiveRecord::Base.transaction(requires_new: true) do
        Task.transaction(requires_new: true) do            # the action's own part, undone on its own
          Task.find(data[:task].id).update!(name: 'Rolled back')
          raise ActiveRecord::Rollback
        end
      end
    end
    assert_equal 'Launch', data[:task].reload.name
  ensure
    Task.skip_callback(:commit, :after, :guard_test_commit, raise: false)
    Task.send(:remove_method, :guard_test_commit) if Task.method_defined?(:guard_test_commit)
  end

  test "a save that changes nothing isn't checked (nothing is written); its after_ callbacks run as the user" do
    vault = Vault.create!(name: 'Locked')                                  # site admins only, not audited (an audited model's empty save stops in its audit callback)
    Thread.current[:guard_test_target] = data[:other_task].id
    Vault.define_method(:guard_test_side) { Task.unscoped.find(Thread.current[:guard_test_target]).update!(name: 'Hijacked') if Thread.current[:guard_test_side] }
    Vault.after_save :guard_test_side
    as_member do
      assert Vault.find(vault.id).save                                     # unchanged: no refusal, no write (before: refused)
      assert_raises(VueScaffold::WriteRefused) { Vault.find(vault.id).update!(name: 'Mine') } # a change: checked as before
      Thread.current[:guard_test_side] = true
      assert_raises(VueScaffold::WriteRefused) { Vault.find(vault.id).save } # unchanged: its after_save isn't the system's
    end
    assert_equal [ 'Locked', 'Orbit' ], [ vault.reload.name, data[:other_task].reload.name ]
  ensure
    Vault.skip_callback(:save, :after, :guard_test_side, raise: false)
    Vault.send(:remove_method, :guard_test_side) if Vault.method_defined?(:guard_test_side)
    Thread.current[:guard_test_target] = Thread.current[:guard_test_side] = nil
  end

  test 'update_columns and delete are checked like an update and a destroy' do
    as_member do
      assert_raises(VueScaffold::WriteRefused) { data[:other_task].update_columns(name: 'Mine') }
      assert_raises(VueScaffold::WriteRefused) { Task.find(data[:task].id).update_column(:project_id, data[:other_project].id) } # moved where they can't
      assert_raises(VueScaffold::WriteRefused) { data[:other_task].delete }
      assert VueScaffold::Replication::WriteCheck.unchecked { Task.find(data[:task].id).update_columns(name: 'Countdown') } # their team's task: yes (the write guard's check, not replication's)
    end
    assert_equal 'Orbit', data[:other_task].reload.name
    assert Task.exists?(data[:other_task].id)
  end

  test "has_many / has_one dependents go with an authorized delete; a belongs_to's (a parent) doesn't" do
    assert_includes ActiveRecord::Associations::HasManyAssociation.ancestors, VueScaffold::WriteGuard::Dependency
    assert_includes ActiveRecord::Associations::HasOneAssociation.ancestors, VueScaffold::WriteGuard::Dependency
    assert_not_includes ActiveRecord::Associations::BelongsToAssociation.ancestors, VueScaffold::WriteGuard::Dependency
  end

  test "children the system saves in an after_ callback stay the system's" do
    Task.define_method(:guard_test_group) do
      next unless name == 'With a group'
      group = VueScaffold::Group.new(name: "Group of #{name}", enabled: true)
      group.permissions.build(name: 'read', item: self, permissible_self: true) # (autosaved with the group)
      group.save!
    end
    Task.after_create :guard_test_group
    as_member { assert Task.create!(project: data[:project], name: 'With a group') } # (the member can't create groups or grants)
    assert VueScaffold::Group.find_by!(name: 'Group of With a group').permissions.exists?(name: 'read')
  ensure
    Task.skip_callback(:create, :after, :guard_test_group, raise: false)
    Task.send(:remove_method, :guard_test_group) if Task.method_defined?(:guard_test_group)
  end

  test "a custom action's permission doesn't move a record where the user can't create" do
    data[:group].permissions.create!(name: 'archive', item_type: 'Task', permissible_self: true, permissible_descendants: true) # archive on every task
    bump(data.member)
    as_member do
      VueScaffold::WriteGuard.with_action_permission(Task, 'archive') do
        assert_raises(VueScaffold::WriteRefused) { Task.find(data[:task].id).update!(project: data[:other_project]) }             # moved where they can't create
        assert Task.find(data[:other_task].id).update!(done: true)                                                              # archived where it is: yes
      end
    end
    assert_equal data[:project].id, data[:task].reload.project_id
  end

  test 'children a save stores with it (autosave) are checked as the user’s' do
    editors = VueScaffold::Group.create!(name: 'Editors', enabled: true) # update on projects, no create on tasks
    %w[read update].each { |n| editors.permissions.create!(name: n, item_type: 'Project', permissible_self: true, permissible_descendants: false) }
    editor = user('editor')
    VueScaffold::Membership.create!(user: editor, group: editors, enabled: true)
    VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: editor) do
      project = Project.find(data[:project].id)
      assert project.update(name: 'Apollo II')                               # the project: yes
      project.tasks.build(name: 'Smuggled')
      assert_raises(VueScaffold::WriteRefused) { project.save! }             # its new task: no
    end
    assert_not Task.exists?(name: 'Smuggled')
  end

  test "before_ and around callbacks write as the user; after_ callbacks as the system" do
    target = data[:other_task].id
    Thread.current[:guard_test_target] = target
    hijack = -> { Task.unscoped.find(Thread.current[:guard_test_target]).update!(name: 'Hijacked') }
    Task.define_method(:guard_test_hijack) { hijack.call if name == Thread.current[:guard_test_trigger] }
    elsewhere = data[:other_project].id
    Task.define_method(:guard_test_move) { self.project_id = elsewhere if name == 'Move me' }
    Task.define_method(:guard_test_around) { |&block| hijack.call if name == 'Around'; block.call }
    Task.before_save :guard_test_hijack
    Task.before_save :guard_test_move
    Task.around_save :guard_test_around
    Task.after_save :guard_test_hijack
    as_member do
      Thread.current[:guard_test_trigger] = 'Before'
      assert_raises(VueScaffold::WriteRefused) { Task.create!(project: data[:project], name: 'Before') }  # before_save's write: the user's
      assert_raises(VueScaffold::WriteRefused) { Task.create!(project: data[:project], name: 'Move me') } # what a before_ callback changed: checked
      assert_raises(VueScaffold::WriteRefused) { Task.create!(project: data[:project], name: 'Around') }  # around_save: the user's
    end
    assert_equal 'Orbit', Task.find(target).name
    Thread.current[:guard_test_trigger] = nil
    Task.skip_callback(:save, :before, :guard_test_hijack)
    Task.define_method(:guard_test_hijack) { hijack.call if name == 'After' }
    Task.after_save :guard_test_hijack
    as_member { assert Task.create!(project: data[:project], name: 'After') }                            # after_save's write: the system's
    assert_equal 'Hijacked', Task.find(target).name
    as_member { assert_raises(VueScaffold::WriteRefused) { Task.find(target).update!(name: 'Mine') } }  # and the trust ended with that save
  ensure
    Task.skip_callback(:save, :before, :guard_test_hijack, raise: false)
    Task.skip_callback(:save, :before, :guard_test_move, raise: false)
    Task.skip_callback(:save, :around, :guard_test_around, raise: false)
    Task.skip_callback(:save, :after, :guard_test_hijack, raise: false)
    %i[guard_test_hijack guard_test_move guard_test_around].each { |m| Task.send(:remove_method, m) if Task.method_defined?(m) }
    Thread.current[:guard_test_target] = Thread.current[:guard_test_trigger] = nil
  end

  test "what a record's callbacks write is the system's: a new language makes its translators' group" do
    %w[read create].each { |n| data[:group].permissions.create!(name: n, item_type: 'VueScaffold::Language', permissible_self: true, permissible_descendants: true) }
    bump(data.member)
    sign_in(data.member)
    assert_equal 201, scaffold(:post, '/en/languages', { code: 'it', english_name: 'Italian', name: 'Italiano', enabled: true }).status
    group = VueScaffold::Group.find_by!(name: 'Translation: Italian')        # (after_create: a group the member could never make)
    assert group.permissions.where(name: 'update', item_type: 'VueScaffold::Language').exists?
    as_member { assert_raises(VueScaffold::WriteRefused) { VueScaffold::Group.create!(name: 'Mine') } } # by the request itself: no
  end
end
