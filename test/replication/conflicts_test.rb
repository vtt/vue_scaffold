require 'test_helper'
require_relative 'harness'

# Conflicts (§9.7, §11): recorded once, by the node whose write lost, and only
# when the writes were concurrent; schema pauses (§13).
class ReplicationConflictsTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) }

  def insert_parent(node, name) = node.value("INSERT INTO app.parents (name) VALUES (#{node.sql.quote(name)}) RETURNING id")
  def conflicts = @nodes.to_h { |node| [ node.name, node.rows('SELECT kind, record_id FROM admin.vs_conflicts ORDER BY cid') ] }

  test 'the same column edited on two nodes at once: recorded once, where the losing edit was made' do
    id = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET name = 'from a' WHERE id = '#{id}'")
    sleep 0.002
    @c.exec("UPDATE app.parents SET name = 'from c' WHERE id = '#{id}'") # later: wins
    H.sync(@nodes)
    assert_equal({ 'a' => [ [ 'overwritten', id ] ], 'b' => [], 'c' => [] }, conflicts)
    detail = JSON.parse(@a.value('SELECT detail FROM admin.vs_conflicts'))
    assert_equal 'from c', detail.dig('values', 'name'), 'the values that replaced a\'s (updated_at too: the app\'s trigger)'
  end

  test 'the same values written on two nodes at once (as at boot, each loading the same pages): no conflict, the later write kept' do
    id = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET name = 'loaded', prefs = '{\"lang\": \"en\"}' WHERE id = '#{id}'")
    sleep 0.002
    @c.exec("UPDATE app.parents SET name = 'loaded', prefs = '{\"lang\": \"en\"}' WHERE id = '#{id}'") # (updated_at differs: the app's trigger)
    H.sync(@nodes)
    assert_equal({ 'a' => [], 'b' => [], 'c' => [] }, conflicts)
    stamps = @nodes.map { |node| node.value("SELECT updated_at::text FROM app.parents WHERE id = '#{id}'") }
    assert_equal [ @c.value("SELECT updated_at::text FROM app.parents WHERE id = '#{id}'") ] * 3, stamps # (the later write's, everywhere)
  end

  test 'one real difference among equal values: a conflict, its values the differing ones' do
    id = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET name = 'loaded', body = 'old text' WHERE id = '#{id}'")
    sleep 0.002
    @c.exec("UPDATE app.parents SET name = 'loaded', body = 'new text' WHERE id = '#{id}'")
    H.sync(@nodes)
    assert_equal({ 'a' => [ [ 'overwritten', id ] ], 'b' => [], 'c' => [] }, conflicts)
    assert_equal({ 'body' => 'new text' }, JSON.parse(@a.value('SELECT detail FROM admin.vs_conflicts'))['values']) # (name, updated_at: nothing lost)
  end

  test "a table's quiet columns (vs_quiet_columns) differing alone: no conflict" do
    @nodes.each { |node| VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] }, quiet_columns: { 'app.parents' => %w[n] }) }
    assert_equal '{n}', @a.value("SELECT quiet_columns::text FROM admin.vs_tables WHERE name = 'app.parents'")
    id = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET name = 'loaded', n = 1 WHERE id = '#{id}'")
    sleep 0.002
    @c.exec("UPDATE app.parents SET name = 'loaded', n = 2 WHERE id = '#{id}'")
    H.sync(@nodes)
    assert_equal({ 'a' => [], 'b' => [], 'c' => [] }, conflicts)
    assert_equal %w[2 2 2], @nodes.map { |node| node.value("SELECT n FROM app.parents WHERE id = '#{id}'") }
  end

  # an alert cleared on two nodes at once (found in the vpn app's
  # production: an 'overwritten' conflict for two stamps of one clear)
  test "a table's quiet_when_set columns: both set, only their values differing, no conflict; one NULL, the other set, a conflict" do
    @nodes.each { |node| VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] }, quiet_when_set: { 'app.parents' => %w[n] }) }
    assert_equal '{n}', @a.value("SELECT quiet_when_set::text FROM admin.vs_tables WHERE name = 'app.parents'")
    id = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET n = 1 WHERE id = '#{id}'")
    sleep 0.002
    @c.exec("UPDATE app.parents SET n = 2 WHERE id = '#{id}'")
    H.sync(@nodes)
    assert_equal({ 'a' => [], 'b' => [], 'c' => [] }, conflicts, 'both set: two stamps of the same event')
    assert_equal %w[2 2 2], @nodes.map { |node| node.value("SELECT n FROM app.parents WHERE id = '#{id}'") }

    @a.exec("UPDATE app.parents SET n = NULL WHERE id = '#{id}'") # (reopened here)
    sleep 0.002
    @c.exec("UPDATE app.parents SET n = 3 WHERE id = '#{id}'")    # (stamped there: later, wins)
    H.sync(@nodes)
    assert_equal({ 'a' => [ [ 'overwritten', id ] ], 'b' => [], 'c' => [] }, conflicts, 'NULL against a value: a real difference')

    @a.exec("UPDATE app.parents SET n = 4 WHERE id = '#{id}'")
    sleep 0.002
    @c.exec("UPDATE app.parents SET n = NULL WHERE id = '#{id}'") # (the later NULL wins: a's value lost)
    H.sync(@nodes)
    assert_equal 2, conflicts['a'].size, 'a value against a NULL: a conflict too'
    assert_equal [ nil ] * 3, @nodes.map { |node| node.value("SELECT n FROM app.parents WHERE id = '#{id}'") }
  end

  # what app alerts rely on (docs/design/app-alerts.md §6.2): every node
  # writes an alert's row under the same id (a UUIDv5 of its key), so two
  # nodes cut off from each other may both insert it
  test 'the same row (one id) inserted on two nodes at once: one row everywhere, the later insert\'s (two lives: §9.4), no conflict recorded' do
    @nodes.each { |node| VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] }, quiet_columns: { 'app.parents' => %w[n] }) }
    id = Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, 'vs_alert:/disk:/var')
    @a.exec("INSERT INTO app.parents (id, name, n) VALUES ('#{id}', 'disk full', 1)")
    sleep 0.002
    @c.exec("INSERT INTO app.parents (id, name, n) VALUES ('#{id}', 'disk full', 2)")
    H.sync(@nodes)
    assert_equal({ 'a' => [], 'b' => [], 'c' => [] }, conflicts)
    assert_equal [ [ '1', '2' ] ] * 3, @nodes.map { |node| [ node.value("SELECT count(*) FROM app.parents WHERE id = '#{id}'"), node.value("SELECT n FROM app.parents WHERE id = '#{id}'") ] }
    other = Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, 'vs_alert:/disk:/home')
    @a.exec("INSERT INTO app.parents (id, name) VALUES ('#{other}', 'a saw this')")
    sleep 0.002
    @c.exec("INSERT INTO app.parents (id, name) VALUES ('#{other}', 'c saw that')")
    H.sync(@nodes)
    assert_equal({ 'a' => [], 'b' => [], 'c' => [] }, conflicts) # (two lives, not two writes of one: the earlier ends, unrecorded)
    assert_equal [ 'c saw that' ] * 3, @nodes.map { |node| node.value("SELECT name FROM app.parents WHERE id = '#{other}'") }
  end

  test 'an edit made after seeing another is no conflict' do
    id = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET name = 'one' WHERE id = '#{id}'")
    H.sync(@nodes)
    @c.exec("UPDATE app.parents SET name = 'two' WHERE id = '#{id}'")
    H.sync(@nodes)
    assert_equal({ 'a' => [], 'b' => [], 'c' => [] }, conflicts)
  end

  test 'an edit lost to a concurrent delete: recorded where the edit was made' do
    id = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET name = 'edited' WHERE id = '#{id}'")
    @a.exec("DELETE FROM app.parents WHERE id = '#{id}'")
    H.sync(@nodes)
    assert_equal({ 'a' => [], 'b' => [ [ 'edit_lost_to_delete', id ] ], 'c' => [] }, conflicts)
  end

  test 'a child added while its parent was deleted elsewhere: recorded where the child was added' do
    pid = insert_parent(@a, 'Apollo')
    H.sync(@nodes)
    cid = @c.value("INSERT INTO app.children (parent_id, name) VALUES ('#{pid}', 'x') RETURNING id")
    @a.exec("DELETE FROM app.parents WHERE id = '#{pid}'")
    H.sync(@nodes)
    @nodes.each { |node| assert_equal '0', node.value('SELECT count(*) FROM app.children'), node.name }
    assert_includes conflicts['c'], [ 'deleted_with_parent', cid ] # (and the parent: the app's triggers touched it on c)
    assert_equal [], conflicts['b']
  end

  test 'a node a migration behind pauses delivery until it catches up' do
    @a.exec('ALTER TABLE app.parents ADD COLUMN rank integer')
    VueScaffold::Replication.attach_all!(@a.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    id = @a.value("INSERT INTO app.parents (name, rank) VALUES ('Apollo', 3) RETURNING id")
    error = assert_raises(VueScaffold::Replication::Refused) { H.deliver(@a, @b) }
    assert_equal 'paused', error.status
    assert_match(/app\.parents\.rank/, error.message)
    @b.exec('ALTER TABLE app.parents ADD COLUMN rank integer')
    VueScaffold::Replication.attach_all!(@b.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    H.deliver(@a, @b)
    assert_equal '3', @b.value("SELECT rank FROM app.parents WHERE id = '#{id}'")
  end

  # Found by the soak test: a sender kept its table's column numbers for good;
  # a column added while it ran (a migration) failed every change naming it.
  test 'a sender running across a migration knows the new column' do
    peer = VueScaffold::Replication::Sql.connect(@b.conninfo)
    sender = VueScaffold::Replication::Sender.new(@a.sql, peer, peer_origin: @b.origin)
    sender.hello!
    @a.exec("INSERT INTO app.parents (name, body) VALUES ('before', repeat('x', 3000))")
    sender.deliver!
    [ @a, @b ].each do |node|
      node.exec("SET vs.capture = 'off'; ALTER TABLE app.parents ADD COLUMN rank integer, ADD COLUMN notes text; RESET vs.capture")
      VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    end
    id = @a.value("INSERT INTO app.parents (name, rank, notes) VALUES ('after', 7, repeat('n', 3000)) RETURNING id")
    sender.deliver!
    assert_equal [ '7', 3000 ], [ @b.value("SELECT rank FROM app.parents WHERE id = '#{id}'"), @b.value("SELECT length(notes) FROM app.parents WHERE id = '#{id}'").to_i ]
  ensure
    peer&.close
  end

  # Found by the soak test: the check asked the catalog, so a column added by
  # a migration not yet attached (attach runs at its end) let the change
  # through, its value dropped and the rest applied: lost for good.
  test 'a column added but not yet attached here pauses delivery too' do
    @a.exec("SET vs.capture = 'off'; ALTER TABLE app.parents ADD COLUMN rank integer; RESET vs.capture")
    VueScaffold::Replication.attach_all!(@a.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    id = @a.value("INSERT INTO app.parents (name, rank) VALUES ('Gemini', 4) RETURNING id")
    @b.exec("SET vs.capture = 'off'; ALTER TABLE app.parents ADD COLUMN rank integer; RESET vs.capture") # (the migration, still running)
    error = assert_raises(VueScaffold::Replication::Refused) { H.deliver(@a, @b) }
    assert_match(/app\.parents\.rank/, error.message)
    VueScaffold::Replication.attach_all!(@b.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    H.deliver(@a, @b)
    assert_equal '4', @b.value("SELECT rank FROM app.parents WHERE id = '#{id}'")
  end
end
