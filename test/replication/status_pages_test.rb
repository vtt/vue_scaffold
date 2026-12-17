require 'test_helper'

# Replication's status pages (§15), in the dummy app: this database a node
# with one peer. The pages exist only when replication is on, so the test
# registers them, and unregisters them after (other tests see the app as it is).
class ReplicationStatusPagesTest < ScaffoldTestCase
  R = VueScaffold::Replication
  MODELS = [ VueScaffold::ReplicationNode, VueScaffold::ReplicationConflict, VueScaffold::ReplicationJob, VueScaffold::ReplicationAlert, VueScaffold::ReplicationCheck ].freeze

  setup do
    conn = ActiveRecord::Base.connection
    R.install!(conn)
    conn.execute(<<~SQL)
      INSERT INTO #{VueScaffold::SCHEMA}.vs_state (epoch, node, origin) VALUES (gen_random_uuid(), 'fsn', 1);
      INSERT INTO #{VueScaffold::SCHEMA}.vs_nodes (origin, node, conninfo) VALUES
        (1, 'fsn', 'host=10.77.0.1 port=5432 dbname=app'), (2, 'hel', 'host=10.77.0.2 port=5432 dbname=app password=never-shown');
      INSERT INTO #{VueScaffold::SCHEMA}.vs_transactions (origin, xid, seq, at) VALUES (1, '1', 1, now()), (1, '2', 2, now());
      INSERT INTO #{VueScaffold::SCHEMA}.vs_peer_positions (peer, origin, seq) VALUES (2, 1, 1);
      INSERT INTO #{VueScaffold::SCHEMA}.vs_conflicts (kind, tbl, record_id, detail) VALUES ('overwritten', 'public.projects', gen_random_uuid(), '{}');
      INSERT INTO #{VueScaffold::SCHEMA}.vs_jobs (id, job_class, data, kind, state, node) VALUES (gen_random_uuid(), 'CrmSyncJob', '{}', 'owner', 'running', 'fsn');
      INSERT INTO #{VueScaffold::SCHEMA}.vs_peer_status (peer, error, error_at, error_since) VALUES (2, 'could not connect to server', now(), now() - interval '20 minutes');
      INSERT INTO #{VueScaffold::SCHEMA}.vs_alerts (key, message) VALUES ('unreachable:hel', 'hel hasn''t answered for 20 min');
      INSERT INTO #{VueScaffold::SCHEMA}.vs_alerts (key, message, cleared_at) VALUES ('held', '2 changes held', now());
      INSERT INTO #{VueScaffold::SCHEMA}.vs_checks (peer, state, tables, rows, mismatches, detail, started_at, finished_at) VALUES
        ('hel', 'mismatch', 69, 1200, 1, '[{"table": "email.aliases", "id": "00000000-0000-0000-0000-000000000001", "kind": "differs", "columns": ["name"]}]', now(), now()),
        ('ie', 'ok', 69, 1200, 0, '[]', now() - interval '1 day', now() - interval '1 day');
    SQL
    MODELS.each { |m| m.send(:scaffold, :private) }
    VueScaffold::Paths.reset!
  end

  teardown do
    MODELS.each { |m| m.instance_variable_set(:@vs_scaffolded, false) }
    VueScaffold::Paths.reset!
  end

  def row(items, node) = items.find { |i| i.dig('node', 'value') == node }

  test 'an admin sees the nodes: this one\'s state, a peer\'s standing, never a password' do
    as(data.admin)
    nodes = items(scaffold(:get, '/en/replication_nodes'))
    assert_equal %w[fsn hel], nodes.map { |i| i.dig('node', 'value') }
    assert_match(/\AThis node: active; 1 alerts, 0 held/, row(nodes, 'fsn').dig('standing', 'value'))
    assert_match(/\ANot answering since .*: could not connect to server\z/, row(nodes, 'hel').dig('standing', 'value'))
    assert_equal 'host=10.77.0.2 port=5432 dbname=app', row(nodes, 'hel').dig('address', 'value')
    assert_not row(nodes, 'hel')['_actions_'].values_at('update', 'delete').any?, 'read-only' # (not offered at all: the page's rule refuses them)
  end

  test 'no permissions on them: no column on the pages, no grants on their rows (site admins\' by rule)' do
    as(data.admin)
    MODELS.each do |model|
      assert_nil model.reflect_on_association(:permissions), model.name
      assert_not model < VueScaffold::Authorizable, model.name
    end
    %w[replication_nodes replication_conflicts replication_jobs replication_alerts replication_checks].each do |page|
      items(scaffold(:get, "/en/#{page}")).each { |item| assert_not item.key?('permissions'), page }
    end
  end

  test 'an admin sees the conflicts and the replicated jobs' do
    as(data.admin)
    assert_equal [ 'overwritten' ], items(scaffold(:get, '/en/replication_conflicts')).map { |i| i.dig('kind', 'value') }
    assert_equal [ %w[CrmSyncJob running] ], items(scaffold(:get, '/en/replication_jobs')).map { |i| [ i.dig('job_class', 'value'), i.dig('state', 'value') ] }
  end

  test 'the alerts: those on first' do
    as(data.admin)
    alerts = items(scaffold(:get, '/en/replication_alerts'))
    assert_equal [ %w[On hel], %w[Cleared 2] ], alerts.map { |i| [ i.dig('on', 'value'), i.dig('message', 'value').split.first ] }
  end

  test 'the consistency checks: newest first, with the differences' do
    as(data.admin)
    checks = items(scaffold(:get, '/en/replication_checks'))
    assert_equal [ %w[hel Mismatch], %w[ie Ok] ], checks.map { |i| [ i.dig('peer', 'value'), i.dig('state', 'value') ] }
    show = scaffold(:get, "/en/replication_checks/#{VueScaffold::ReplicationCheck.find_by(peer: 'hel').id}")
    assert_includes show.to_json, 'email.aliases 00000000-0000-0000-0000-000000000001: differs (name)'
  end

  test 'nobody else sees them' do
    as(data.member)
    result = scaffold(:get, '/en/replication_nodes')
    assert_includes [ 403, 404 ], result.status
  end

  test "their menus: site admins' alone, never a visitor's or a member's" do
    MODELS.each do |model|
      menu = VueScaffold::Menu.new(name: 't', link: model.name)
      assert menu.accessible?(data.admin), model.name
      assert_not menu.accessible?(data.member), model.name
      assert_not menu.accessible?(VueScaffold.anonymous), model.name
      assert_not model.list_authorized_for?(VueScaffold.anonymous), model.name
      assert_not model.list_authorized_for?(nil), model.name
    end
  end
end
