require 'test_helper'
require_relative 'harness'

# Alerts (§15) and turning replication off (uninstall), on the harness's nodes.
class ReplicationAlertsTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  Alerts = R::Alerts

  setup do
    @a, @b, @c = @nodes = H.build(3)
    R.instance_variable_set(:@settings, R::Settings.new('node' => 'a', 'address' => 'x', 'alerts_to' => [ 'ops@example.org' ]))
  end

  teardown do
    R.remove_instance_variable(:@settings)
    H.teardown(@nodes)
  end

  def on(node = @a) = node.rows('SELECT key FROM admin.vs_alerts WHERE cleared_at IS NULL ORDER BY key').flatten

  # Active Record on node a's database (the app's writes there)
  class NodeRecord < ActiveRecord::Base
    self.abstract_class = true
  end

  class Account < NodeRecord
    self.table_name = 'app.accounts'
  end

  test 'a write that skips claims, refused: kept with the line that wrote it; an alert saying what to do, gone a day after the last' do
    NodeRecord.establish_connection(ActiveRecord::Base.connection_db_config.configuration_hash.merge(database: @a.db))
    R::Refusals.subscribe!
    2.times { assert_raises(ActiveRecord::StatementInvalid) { Account.insert_all([ { login: 'ann' } ]) } }
    table, index, count, source = @a.rows('SELECT tbl, idx, refusals, source FROM admin.vs_refusals').first
    assert_equal [ 'app.accounts', 'app.accounts_login', '2' ], [ table, index, count ]
    assert_match(%r{test/replication/alerts_test\.rb:\d+}, source, 'the app\'s line, not the gem\'s nor Rails\'')
    alert = Alerts.current(@a.sql)['refused:app.accounts:app.accounts_login']
    assert_match(/2 write\(s\) to app.accounts refused since .* unique index app.accounts_login not claimed .* at \S*alerts_test\.rb:\d+.*declare it on the model \(vs_unique_after_the_fact :accounts_login\)/, alert)
    @a.exec("UPDATE admin.vs_refusals SET last_at = now() - interval '2 days'")
    assert_nil Alerts.current(@a.sql)['refused:app.accounts:app.accounts_login'], 'none for a day: cleared'
    assert_raises(ActiveRecord::StatementInvalid) { Account.insert_all([ { login: 'cat' } ]) }
    assert_equal '1', @a.value('SELECT refusals FROM admin.vs_refusals'), 'refused again after that: counted anew'
  ensure
    NodeRecord.remove_connection
    R::Refusals.reset!
  end

  test 'a peer not answering for 10 minutes: an alert, emailed when it starts and when it clears, not on every check' do
    R::Status.error!(@a.sql, @c.origin, 'could not connect to server')
    assert_empty Alerts.current(@a.sql), 'not yet: it may be a blip'
    @a.exec("UPDATE admin.vs_peer_status SET error_since = now() - interval '20 minutes' WHERE peer = #{@c.origin}")
    assert_enqueued_emails(1) { Alerts.check!(@a.sql) }
    assert_equal [ 'unreachable:c' ], on
    assert_match(/c hasn't answered for 20 min: could not connect/, @a.value('SELECT message FROM admin.vs_alerts'))
    assert_enqueued_emails(0) { Alerts.check!(@a.sql) }
    R::Status.contact!(@a.sql, @c.origin)
    assert_enqueued_emails(1) { Alerts.check!(@a.sql) }
    assert_empty on
    assert_equal '1', @a.value('SELECT count(*) FROM admin.vs_alerts WHERE cleared_at IS NOT NULL')
  end

  test 'a peer lacking this node\'s changes for 15 minutes while answering; a paused delivery' do
    @a.exec("INSERT INTO app.parents (name) VALUES ('waits')")
    @a.exec("UPDATE admin.vs_transactions SET at = now() - interval '20 minutes' WHERE origin = #{@a.origin}")
    assert_equal %w[lacking:b lacking:c], Alerts.current(@a.sql).keys.sort
    R::Status.error!(@a.sql, @b.origin, "peer #{@b.origin}: paused unknown: app.parents.rank")
    @a.exec("UPDATE admin.vs_peer_status SET error_since = now() - interval '20 minutes' WHERE peer = #{@b.origin}")
    assert_match(/Delivery to b is paused/, Alerts.current(@a.sql)['paused:b'])
  end

  test 'this node stopped; changes held for an hour; failed jobs' do
    @a.exec("INSERT INTO admin.vs_held (origin, seq, tbl, id, op, v, created_at) VALUES (2, 1, 'app.parents', gen_random_uuid(), 'U', 1, now() - interval '2 hours')")
    @a.exec("INSERT INTO admin.vs_jobs (id, job_class, data, kind, state, finished_at) VALUES (gen_random_uuid(), 'X', '{}', 'any', 'failed', now())")
    @a.exec("UPDATE admin.vs_state SET state = 'stopped', reason = 'restored from a backup'") # (then nothing more is written)
    alerts = Alerts.current(@a.sql)
    assert_equal %w[held jobs_failed stopped], alerts.keys.sort
    assert_match(/This node \(a\) is stopped: restored from a backup/, alerts['stopped'])
  end

  test 'failed jobs: which, how many of each, the latest error; said to be the jobs\' own failure' do
    insert = ->(job, error, ago) { @a.exec("INSERT INTO admin.vs_jobs (id, job_class, data, kind, state, error, finished_at) VALUES (gen_random_uuid(), '#{job}', '{}', 'owner', 'failed', '#{error}', now() - interval '#{ago} minutes')") }
    insert.('DeleteJob', 'older', 5)
    insert.('DeleteJob', "||Unable to\n  save", 1)
    insert.('SyncJob', 'other', 3)
    insert.('OldJob', 'long ago', 2 * 24 * 60) # (over a day: not counted)
    message = Alerts.current(@a.sql)['jobs_failed']
    assert_equal '3 replicated job(s) failed in the last day: DeleteJob ×2, SyncJob (the latest error: Unable to save). ' \
                 'A job-specific failure (the job itself, not replication between nodes): Replication > Jobs lists them', message
  end

  test "the alert mail: a replication check, the setup said (one node alone, or several)" do
    single = VueScaffold::ReplicationMailer.alert_notice('ops@example.org', 'hel1', [ [ '1 replicated job(s) failed', false ] ], %w[hel1])
    assert_equal 'Replication check on hel1: 1 alert(s)', single.subject.sub(/\A\[[^\]]*\] /, '')
    assert_includes single.text_part.decoded, 'Setup: a single node (hel1): no peers, nothing replicated between nodes'
    several = VueScaffold::ReplicationMailer.alert_notice('ops@example.org', 'b', [ [ 'x', true ] ], %w[a b c])
    assert_equal 'Replication check on b: cleared', several.subject.sub(/\A\[[^\]]*\] /, '')
    assert_includes several.html_part.decoded, 'Setup: 3 nodes (a, b, c), this one b.'
    assert_not_includes VueScaffold::ReplicationMailer.alert_notice('ops@example.org', 'a', [ [ 'x', false ] ]).text_part.decoded, 'Setup:'
  end

  test 'a foreign key of a replicated table with no index: an alert naming it, cleared by an index; a warning when attaching' do
    assert_empty R::Attach.unindexed_foreign_keys(@a.sql)
    @a.exec('DROP INDEX app.children_parent_id')
    assert_equal [ [ 'app.children', [ 'parent_id' ], 'app.parents' ] ], R::Attach.unindexed_foreign_keys(@a.sql)
    assert_match(/1 foreign key\(s\) of replicated tables have no index: app\.children \(parent_id\) -> app\.parents/, Alerts.current(@a.sql)['unindexed_fk'])
    _, err = capture_io { R.prepare!(@a.sql) }
    assert_match(/foreign key\(s\) without an index: app\.children \(parent_id\) -> app\.parents/, err)
    # a partial index doesn't count, unless only on the key being set; one led
    # by the column does, whatever follows
    @a.exec("CREATE INDEX children_some ON app.children (parent_id) WHERE name IS NOT NULL")
    assert_equal 1, R::Attach.unindexed_foreign_keys(@a.sql).size
    @a.exec("CREATE INDEX children_set ON app.children (parent_id) WHERE parent_id IS NOT NULL")
    assert_empty R::Attach.unindexed_foreign_keys(@a.sql)
    @a.exec('DROP INDEX app.children_set')
    @a.exec('CREATE INDEX children_parent_name ON app.children (parent_id, name)')
    assert_empty R::Attach.unindexed_foreign_keys(@a.sql)
    assert_nil Alerts.current(@a.sql)['unindexed_fk']
    _, err = capture_io { R.prepare!(@a.sql) }
    assert_no_match(/without an index/, err)
  end

  test 'uninstall: no triggers, no version columns, no replication tables; the data stays and writes go on' do
    id = @a.value("INSERT INTO app.parents (name) VALUES ('kept') RETURNING id")
    R.uninstall!(@a.sql)
    assert_equal '0', @a.value("SELECT count(*) FROM pg_attribute WHERE attname = '__vs_sync__' AND NOT attisdropped")
    assert_equal '0', @a.value("SELECT count(*) FROM pg_trigger WHERE tgname IN ('zz_vs_replicate', '_vs_log')")
    assert_equal '0', @a.value("SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'admin' AND c.relname LIKE 'vs\\_%'")
    assert_equal '0', @a.value("SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'admin' AND p.proname LIKE 'vs\\_%'")
    assert_equal 'kept', @a.value("SELECT name FROM app.parents WHERE id = '#{id}'")
    @a.exec("INSERT INTO app.accounts (login) VALUES ('no claims now')")
  end
end
