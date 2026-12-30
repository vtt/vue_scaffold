require 'test_helper'
require 'rake'

# The replication's parts with the whole platform (VueScaffold::Replication::Railtie
# beside the Engine), and the health endpoints apart from the app's errors.
class ReplicationPartsTest < ActiveSupport::TestCase
  REQUEST = { 'PATH_INFO' => '/somewhere', 'REQUEST_METHOD' => 'GET' }.freeze

  test "the health endpoints answer to themselves; the app's errors, its 404s too, are the app's (found: any of them a 503 in JSON)" do
    [ VueScaffold::Replication::Health, VueScaffold::Alerts::Health ].each do |middleware|
      error = assert_raises(ArgumentError) { middleware.new(->(_env) { raise ArgumentError, 'the app' }).call(REQUEST) }
      assert_equal 'the app', error.message
      assert_equal 404, middleware.new(->(_env) { [ 404, {}, [] ] }).call(REQUEST).first
    end
    # its own failure: still a 503 in JSON
    report = VueScaffold::Replication::Health.method(:report)
    VueScaffold::Replication::Health.define_singleton_method(:report) { |_conn| raise PG::ConnectionBad, 'down' }
    status, _, body = VueScaffold::Replication::Health.new(->(_env) { flunk 'not the app' }).call('PATH_INFO' => VueScaffold::Replication::Health::PATH, 'REQUEST_METHOD' => 'GET')
    assert_equal [ 503, 'error' ], [ status, JSON.parse(body.first)['status'] ]
  ensure
    VueScaffold::Replication::Health.define_singleton_method(:report, report) if report
  end

  test 'both middlewares, each once; every replication task defined once (the Railtie, not also the Engine)' do
    names = Rails.application.middleware.map(&:name)
    assert_equal 1, names.count('VueScaffold::Replication::Health')
    assert_equal 1, names.count('VueScaffold::Alerts::Health')
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    %w[vue_scaffold:replication:run vue_scaffold:replication:attach vue_scaffold:replication:capture_off vue_scaffold:jobs:schedules].each do |task|
      assert_equal 1, Rake::Task[task].actions.size, task
    end
    assert_equal 1, Rake::Task['db:migrate'].prerequisites.count('vue_scaffold:replication:capture_off')
    assert_not VueScaffold.replication_only?
  end
end
