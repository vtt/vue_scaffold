require 'test_helper'

# Untracked columns (vs_untracked_columns): bookkeeping a job writes over and
# over (a sync's synced_at). A save changing only them writes them but makes
# no audit entry and leaves updated_at alone; with another change, the
# entry leaves them out.
class AuditUntrackedTest < ActiveSupport::TestCase
  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
    Project.define_singleton_method(:vs_untracked_columns) { %w[budget] } # (budget playing a sync's time)
  end

  teardown { Project.singleton_class.send(:remove_method, :vs_untracked_columns) }

  def entries(record) = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: record.id, event: 'updated')

  test 'only untracked columns changed: written, no audit entry, updated_at as it was' do
    project = Project.create!(name: 'Mercury')
    before = project.reload.updated_at
    travel 1.minute do
      project.update!(budget: 7)
    end
    assert_equal 7, project.reload.budget
    assert_equal before, project.updated_at
    assert_empty entries(project)
  end

  test 'with another change: recorded and timed, the untracked column left out of the entry' do
    project = Project.create!(name: 'Venus')
    before = project.reload.updated_at
    travel 1.minute do
      project.update!(budget: 9, name: 'Venus 2')
    end
    assert_operator project.reload.updated_at, :>, before
    changes = entries(project).sole.data['changes']
    assert_equal [ 'Venus', 'Venus 2' ], changes['name']
    assert_not changes.key?('budget')
  end

  test 'none declared: every change recorded, as before' do
    Project.singleton_class.send(:remove_method, :vs_untracked_columns)
    project = Project.create!(name: 'Mars')
    project.update!(budget: 3)
    assert_equal [ nil, 3 ], entries(project).sole.data['changes']['budget']
    Project.define_singleton_method(:vs_untracked_columns) { %w[budget] } # (for the teardown)
  end
end
