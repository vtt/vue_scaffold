require 'test_helper'
require 'rake'

# vue_scaffold:jobs:schedules (run after a replication join): every job class
# with a CRON has skiplock's row; missing ones scheduled (Skiplock::Cron.setup),
# else the task fails. skiplock isn't in the test app: a stand-in of its own.
class JobsSchedulesTaskTest < ActiveSupport::TestCase
  class VsScheduledProbeJob < ActiveJob::Base
    CRON = '* * * * *'
  end

  # skiplock's Job and Cron as far as the task uses them
  def cron_jobs = ActiveJob::Base.descendants.select { |j| j.name && j.const_defined?('CRON') }.map(&:name) # (the gem's own too)

  def with_skiplock(rows, on_setup: ->(r) { r.replace(cron_jobs) })
    relation = Object.new
    relation.define_singleton_method(:not) { |*| self }
    relation.define_singleton_method(:distinct) { self }
    relation.define_singleton_method(:pluck) { |*| rows.dup }
    job = Class.new { define_singleton_method(:where) { |*| relation } }
    cron = Class.new { define_singleton_method(:setup) { on_setup.call(rows) } }
    Object.const_set(:Skiplock, Module.new)
    Skiplock.const_set(:Job, job)
    Skiplock.const_set(:Cron, cron)
    yield
  ensure
    Object.send(:remove_const, :Skiplock) if Object.const_defined?(:Skiplock, false)
  end

  def run_task
    Rails.application.load_tasks unless Rake::Task.task_defined?('vue_scaffold:jobs:schedules')
    task = Rake::Task['vue_scaffold:jobs:schedules']
    task.reenable
    out, = capture_io { task.invoke }
    out
  end

  test 'all in place: said; missing: scheduled; still missing: fails' do
    assert_match(/no skiplock here/, run_task)
    Rails.application.eager_load!
    with_skiplock(cron_jobs) { assert_match(/CRON jobs: all \d+ scheduled/, run_task) }
    with_skiplock([]) { assert_match(/not scheduled: .*VsScheduledProbeJob.*scheduling them.*scheduled now/m, run_task) }
    with_skiplock([], on_setup: ->(_) {}) do
      error = assert_raises(SystemExit) { capture_io { run_task } }
      assert_not error.success?
    end
  end
end
