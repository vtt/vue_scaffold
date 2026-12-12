require 'test_helper'

# Replicated jobs (§14), in the dummy app: this database a node of its own
# (so it alone is a majority), the app's backend the test adapter.
class ReplicationJobsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  R = VueScaffold::Replication
  Jobs = R::Jobs

  class AnyJob < ActiveJob::Base
    vs_replicated :any
    cattr_accessor :ran, default: []
    def perform(x) = (ran << x)
  end

  class ElsewhereJob < ActiveJob::Base
    vs_replicated owner: :away
    def perform = nil
  end

  class HereJob < ActiveJob::Base
    vs_replicated # the owner from replication.yml (jobs.owner: here)
    def perform = nil
  end

  class RetryingJob < ActiveJob::Base
    vs_replicated :any
    retry_on RuntimeError, wait: 0, attempts: 3
    def perform = raise('not yet')
  end

  class CronJob < ActiveJob::Base
    vs_cron '*/15 * * * *'
    def perform = nil
  end

  setup do
    conn = ActiveRecord::Base.connection
    R.install!(conn)
    conn.execute(<<~SQL)
      INSERT INTO #{VueScaffold::SCHEMA}.vs_state (epoch, node, origin) VALUES (gen_random_uuid(), 'here', 1);
      INSERT INTO #{VueScaffold::SCHEMA}.vs_nodes (origin, node) VALUES (1, 'here');
    SQL
    R.instance_variable_set(:@settings, R::Settings.new('node' => 'here', 'address' => '127.0.0.1', 'password' => 'x', 'jobs' => { 'owner' => 'here' }))
    R::Claiming.reset!
    AnyJob.ran = []
  end

  teardown do
    R.remove_instance_variable(:@settings)
    R::Claiming.reset!
  end

  def row(id) = ActiveRecord::Base.connection.select_one("SELECT state, node, kind, owner FROM #{VueScaffold::SCHEMA}.vs_jobs WHERE id = '#{id}'")

  test 'an any-node job: queued in the replicated table, claimed, run through the app\'s backend once, done' do
    job = AnyJob.perform_later(7)
    assert_equal({ 'state' => 'pending', 'node' => nil, 'kind' => 'any', 'owner' => nil }, row(job.job_id))
    assert_enqueued_with(job: Jobs::RunJob, args: [ job.job_id ]) { assert_equal 1, Jobs.tick! }
    assert_equal 'running', row(job.job_id)['state']
    assert_equal 0, Jobs.tick!, 'not twice'
    perform_enqueued_jobs(only: Jobs::RunJob)
    assert_equal [ 7 ], AnyJob.ran
    assert_equal 'done', row(job.job_id)['state']
    assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_claims").to_i
  end

  test 'an owner job runs on its owner only' do
    away = ElsewhereJob.perform_later
    here = HereJob.perform_later
    Jobs.tick!
    assert_equal 'pending', row(away.job_id)['state']
    assert_equal({ 'state' => 'running', 'node' => 'here', 'kind' => 'owner', 'owner' => 'here' }, row(here.job_id))
  end

  test 'an any-node job needs a majority: one node of two can\'t run it' do
    ActiveRecord::Base.connection.execute("INSERT INTO #{VueScaffold::SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (2, 'away', 'host=127.0.0.1 port=1 dbname=x')")
    job = AnyJob.perform_later(1)
    assert_equal 0, Jobs.tick!
    assert_equal 'pending', row(job.job_id)['state']
    assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_claims").to_i, 'its grant withdrawn'
  end

  test 'a job\'s own retry queues it again for the cluster, any node may take it' do
    job = RetryingJob.perform_later
    Jobs.tick!
    perform_enqueued_jobs(only: Jobs::RunJob)
    assert_equal 'pending', row(job.job_id)['state']
  end

  test 'a cron slot is one job for the cluster: the same id and version on every node' do
    slot = Time.utc(2026, 12, 11, 10, 30)
    Jobs.cron!(ActiveRecord::Base.connection, slot + 10)
    Jobs.cron!(ActiveRecord::Base.connection, slot + 40)
    rows = ActiveRecord::Base.connection.select_rows("SELECT id, job_class FROM #{VueScaffold::SCHEMA}.vs_jobs")
    assert_equal [ [ Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_cron:#{CronJob.name}:#{slot.iso8601}"), CronJob.name ] ], rows
    Jobs.cron!(ActiveRecord::Base.connection, Time.utc(2026, 12, 11, 10, 31))
    assert_equal 1, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_jobs").to_i, '10:31 is no slot'
  end

  test 'cron expressions' do
    every15 = Jobs::Cron.new('*/15 * * * *')
    assert every15.match?(Time.utc(2026, 1, 1, 3, 45))
    assert_not every15.match?(Time.utc(2026, 1, 1, 3, 44))
    weekdays = Jobs::Cron.new('0 9 * * 1-5')
    assert weekdays.match?(Time.utc(2026, 12, 11, 9, 0))   # a Friday
    assert_not weekdays.match?(Time.utc(2026, 12, 12, 9, 0)) # Saturday
    assert Jobs::Cron.new('0 0 1 * 0').match?(Time.utc(2026, 11, 1)) # the 1st or a Sunday
    assert_raises(ArgumentError) { Jobs::Cron.new('61 * * * *') }
  end

  test 'replication off: an ordinary job' do
    R.instance_variable_set(:@settings, nil)
    assert_enqueued_with(job: AnyJob) { AnyJob.perform_later(1) }
  end
end
