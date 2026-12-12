require 'test_helper'
require_relative 'harness'

# What the app sees of applied changes (§9.8), on the nodes of the harness:
# hooks run once per change, from where they last stopped; a hook's
# replicated write is refused.
class ReplicationHooksTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  Hooks = VueScaffold::Replication::Hooks

  setup { @a, @b = @nodes = H.build(2) }
  teardown { H.teardown(@nodes) }

  def run_hooks(node)
    seen = []
    original = Hooks.method(:applied!)
    Hooks.define_singleton_method(:applied!) { |changes| seen << changes }
    Hooks.run!(node.sql)
    seen
  ensure
    Hooks.define_singleton_method(:applied!, original)
  end

  test 'hooks see each applied change once, grouped by table and action' do
    run_hooks(@b) # the first run starts from now
    id = @a.value("INSERT INTO app.parents (name) VALUES ('Apollo') RETURNING id")
    @a.exec("UPDATE app.parents SET name = 'Apollo 11' WHERE id = '#{id}'")
    gone = @a.value("INSERT INTO app.parents (name) VALUES ('gone') RETURNING id")
    @a.exec("DELETE FROM app.parents WHERE id = '#{gone}'")
    H.deliver(@a, @b)
    seen = run_hooks(@b).reduce({}) { |all, changes| all.merge(changes) { |_, x, y| x.merge(y) { |_, i, j| i + j } } }
    assert_equal({ updated: [ id ], deleted: [ gone ] }, seen['app.parents'].slice(:updated, :deleted, :created).transform_values(&:sort).reject { |_, v| v.empty? })
    assert_empty run_hooks(@b), 'nothing twice'
  end

  test 'a hook writing replicated data is refused' do
    error = assert_raises(PG::Error) do
      @b.sql.transaction do
        @b.exec("SET LOCAL vs.hook = 'on'")
        @b.exec("INSERT INTO app.parents (name) VALUES ('from a hook')")
      end
    end
    assert_match(/node-local data only/, error.message)
  end
end

# The gem's own hooks, in the dummy app: open pages told, permissions
# reloaded, conflicts written to the record's audit trail.
class ReplicationAppHooksTest < ActiveSupport::TestCase
  include ActionCable::TestHelper
  include ActionMailer::TestHelper

  Hooks = VueScaffold::Replication::Hooks

  test 'a change applied to a scaffolded record is signalled to open pages' do
    project = Project.create!(name: 'Apollo')
    assert_broadcasts(VueScaffold::Live.stream_for_model('Project'), 1) do
      Hooks.applied!({ 'public.projects' => { updated: [ project.id ] } })
    end
  end

  test 'a membership applied from another node makes open pages reload permissions' do
    assert_broadcasts(VueScaffold::Live::SETTINGS_STREAM, 1) do
      Hooks.applied!({ "#{VueScaffold::SCHEMA}.memberships" => { created: [ SecureRandom.uuid ] } })
    end
  end

  test 'a conflict recorded here becomes an audit entry on the record' do
    conn = ActiveRecord::Base.connection
    VueScaffold::Replication.install!(conn)
    conn.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_state (epoch, node, origin) VALUES (gen_random_uuid(), 'here', 1)")
    project = Project.create!(name: 'Apollo')
    conn.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_conflicts (kind, tbl, record_id, detail) VALUES ('overwritten', 'public.projects', '#{project.id}', '{\"values\": {\"name\": \"x\"}}')")
    assert_equal 1, Hooks.report_conflicts!(conn)
    audit = VueScaffold::Audit.where(item_type: 'Project', item_id: project.id, event: 'conflict').sole
    assert_match(/replaced by one made at the same time/, audit.message)
    assert_equal 'overwritten', audit.meta['conflict']
    assert_equal 0, Hooks.report_conflicts!(conn), 'reported once'
  end

  test 'a record made here that lost a unique value goes to the recycle bin, and its maker is told' do
    conn = ActiveRecord::Base.connection
    VueScaffold::Replication.install!(conn)
    conn.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_state (epoch, node, origin) VALUES (gen_random_uuid(), 'fsn', 1)")
    maker = VueScaffold::User.create!(login: 'maker', name: 'Maker', email: 'maker@example.org', password: 'Gem-tests-pass-1', enabled: true)
    project = nil
    VueScaffold::Audit.set(operator: maker.login) { project = Project.create!(name: 'Twin') }
    row = project.attributes.transform_values { |v| v.respond_to?(:iso8601) ? v.iso8601(6) : v }
    Project.where(id: project.id).delete_all # (as the apply deleted it)
    detail = { 'index' => 'public.index_projects_on_name', 'key' => [ 'Twin' ], 'row' => row }
    conn.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_conflicts (kind, tbl, record_id, detail) VALUES ('unique_loser', 'public.projects', '#{project.id}', #{conn.quote(JSON.generate(detail))})")
    assert_enqueued_emails(1) { Hooks.report_conflicts!(conn) }
    deleted = VueScaffold::Audit.where(item_type: 'Project', item_id: project.id, event: 'deleted').sole
    assert_equal 'Twin', deleted.data.dig('attributes', 'name'), 'restorable from the recycle bin'
    conflict = VueScaffold::Audit.where(item_type: 'Project', item_id: project.id, event: 'conflict').sole
    assert_match(/another record had taken first/, conflict.message)
  end
end

# Jobs that can't be undone wait until replication has settled (§11.3).
class ReplicationWaitSettledTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  class CouponJob < ActiveJob::Base
    vs_wait_settled
    cattr_accessor :sent, default: []
    def perform(project) = (sent << project.id)
  end

  setup { CouponJob.sent = [] }

  def with_settled(value)
    original = VueScaffold::Replication.method(:settled?)
    VueScaffold::Replication.define_singleton_method(:settled?) { |*| value }
    yield
  ensure
    VueScaffold::Replication.define_singleton_method(:settled?, original)
  end

  test 'not settled: queued again, not run' do
    project = Project.create!(name: 'Coupon')
    with_settled(false) do
      assert_enqueued_jobs(1, only: CouponJob) { CouponJob.perform_now(project) }
    end
    assert_empty CouponJob.sent
  end

  test 'settled: run; the record gone (it lost): not run' do
    project = Project.create!(name: 'Coupon')
    with_settled(true) { CouponJob.perform_now(project) }
    assert_equal [ project.id ], CouponJob.sent
    gone = Project.create!(name: 'Gone')
    Project.where(id: gone.id).delete_all
    with_settled(true) { CouponJob.perform_now(gone) }
    assert_equal [ project.id ], CouponJob.sent
  end
end
