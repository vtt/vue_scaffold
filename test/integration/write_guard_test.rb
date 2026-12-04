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

  test "an action's own rollback still undoes its writes" do
    Task.define_singleton_method(:guard_test_rollback) do
      transaction do
        Task.find(Thread.current[:guard_test_row]).update!(name: 'Rolled back')
        raise ActiveRecord::Rollback
      end
    end
    Thread.current[:guard_test_row] = data[:task].id
    VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.admin) do
      ActiveRecord::Base.transaction(requires_new: true, joinable: false) { Task.guard_test_rollback } # (as Handler#perform runs an action)
    end
    assert_equal 'Launch', data[:task].reload.name
  ensure
    Task.singleton_class.remove_method(:guard_test_rollback) if Task.respond_to?(:guard_test_rollback)
    Thread.current[:guard_test_row] = nil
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
