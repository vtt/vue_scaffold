require 'test_helper'
require_relative 'harness'

# Columns and tables dropped or renamed (§13), in a rolling deploy's order:
# each node migrates in turn (capture off, then attach, as db:migrate does),
# writing meanwhile. Found probing schema changes: a change still in a log
# naming a column or table dropped since stopped its sender for good (every
# later change behind it), and a rename left each row's column versions
# under the old name (two nodes apart for good).
class ReplicationSchemaChangesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  LOCAL = { 'app.parents' => %w[child_count] }.freeze

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) }

  def migrate(node, sql)
    node.exec("SET vs.capture = 'off'; #{sql}; RESET vs.capture")
    R.attach_all!(node.sql, schemas: %w[app], local_columns: LOCAL)
  end

  def paused(from, to) = assert_raises(R::Refused) { H.deliver(from, to) }.tap { |e| assert_equal 'paused', e.status }

  def value(node, col, id) = node.value("SELECT #{col} FROM app.parents WHERE id = '#{id}'")

  def sync_keys(node, id) = JSON.parse(value(node, '__vs_sync__', id)).keys

  test 'a column dropped while a node not migrated yet still writes it: paused until that node drops it, then on' do
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents ADD COLUMN extra text') }
    id = @a.value("INSERT INTO app.parents (name, extra) VALUES ('x', 'e1') RETURNING id")
    H.sync(@nodes)
    migrate(@a, 'ALTER TABLE app.parents DROP COLUMN extra')
    @b.exec("UPDATE app.parents SET extra = 'e2', name = 'from b' WHERE id = '#{id}'")
    assert_match(/app\.parents\.extra/, paused(@b, @a).message)
    [ @b, @c ].each { |node| migrate(node, 'ALTER TABLE app.parents DROP COLUMN extra') }
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET name = 'later' WHERE id = '#{id}'")
    H.sync(@nodes)
    assert_equal %w[later later later], @nodes.map { |node| value(node, 'name', id) }
  end

  test 'a column dropped with a node away: its peers\' inserts from before (every column logged) still reach it' do
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents ADD COLUMN extra text') }
    H.sync(@nodes)
    id = @b.value("INSERT INTO app.parents (name) VALUES ('while c away') RETURNING id") # (the app no longer writes extra)
    H.deliver(@b, @a)
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents DROP COLUMN extra') }
    H.sync(@nodes)
    assert_equal 'while c away', value(@c, 'name', id)
  end

  test 'a table dropped with changes still in a log: its changes left out, the rest of their transactions and the later ones delivered' do
    id = @b.value("INSERT INTO app.parents (name) VALUES ('x') RETURNING id")
    @b.exec("INSERT INTO app.children (parent_id, name) VALUES ('#{id}', 'kid')")
    @nodes.each { |node| migrate(node, 'DROP TABLE app.children') }
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET name = 'later' WHERE id = '#{id}'")
    H.sync(@nodes)
    assert_equal %w[later later later], @nodes.map { |node| value(node, 'name', id) }
  end

  test 'a table dropped here first: a change for it from a node not migrated pauses, not fails' do
    id = @a.value("INSERT INTO app.parents (name) VALUES ('x') RETURNING id")
    kid = @a.value("INSERT INTO app.children (parent_id, name) VALUES ('#{id}', 'kid') RETURNING id")
    H.sync(@nodes)
    migrate(@a, 'DROP TABLE app.children')
    @b.exec("DELETE FROM app.children WHERE id = '#{kid}'")
    assert_match(/app\.children/, paused(@b, @a).message)
    [ @b, @c ].each { |node| migrate(node, 'DROP TABLE app.children') }
    H.sync(@nodes)
  end

  test 'a column renamed: each row\'s versions follow it (the app\'s triggers not run), writes on both sides of the deploy converge' do
    id = @a.value("INSERT INTO app.parents (name, n) VALUES ('x', 1) RETURNING id")
    @a.exec("UPDATE app.parents SET n = 2 WHERE id = '#{id}'") # (a column's own version: an insert has the row's only)
    H.sync(@nodes)
    assert_includes sync_keys(@a, id), 'n'
    touched = value(@a, 'updated_at', id)
    migrate(@a, 'ALTER TABLE app.parents RENAME COLUMN n TO num')
    assert_includes sync_keys(@a, id), 'num'
    assert_not_includes sync_keys(@a, id), 'n'
    assert_equal touched, value(@a, 'updated_at', id), 'nothing of the app ran'
    assert_equal({ 'n' => 'num' }, JSON.parse(@a.value("SELECT renamed::text FROM admin.vs_tables WHERE name = 'app.parents'")))

    @a.exec("UPDATE app.parents SET num = 4 WHERE id = '#{id}'")
    sleep 0.01
    @b.exec("UPDATE app.parents SET n = 3, name = 'from b' WHERE id = '#{id}'") # (the later write, not migrated yet)
    paused(@a, @b) # (b doesn't know num yet)
    H.deliver(@b, @a) # (its old name taken as the new)
    assert_equal '3', value(@a, 'num', id)
    [ @b, @c ].each { |node| migrate(node, 'ALTER TABLE app.parents RENAME COLUMN n TO num') }
    H.sync(@nodes)
    assert_equal %w[3 3 3], @nodes.map { |node| value(node, 'num', id) }
    row = ->(node) { node.rows("SELECT name, num, __vs_sync__::text FROM app.parents WHERE id = '#{id}'") }
    assert_equal row.(@a), row.(@b), 'the same row, versions and all'
    assert_equal row.(@a), row.(@c)
  end

  test 'a sender started before its node\'s rename sends the old name: taken as the new' do
    id = @a.value("INSERT INTO app.parents (name, n) VALUES ('x', 1) RETURNING id")
    H.sync(@nodes)
    peer = R::Sql.connect(@a.conninfo)
    sender = R::Sender.new(@b.sql, peer, peer_origin: @a.origin)
    sender.hello!
    @b.exec("UPDATE app.parents SET n = 5 WHERE id = '#{id}'")
    sender.deliver!
    [ @a, @b ].each { |node| migrate(node, 'ALTER TABLE app.parents RENAME COLUMN n TO num') }
    @b.exec("UPDATE app.parents SET num = 6 WHERE id = '#{id}'")
    sender.deliver!
    assert_equal '6', value(@a, 'num', id)
  ensure
    peer&.close
  end

  test 'renamed twice: the oldest name arrives as the newest; an old name a new column takes is that column\'s again' do
    id = @a.value("INSERT INTO app.parents (name, n) VALUES ('x', 1) RETURNING id")
    H.sync(@nodes)
    migrate(@a, 'ALTER TABLE app.parents RENAME COLUMN n TO num')
    migrate(@a, 'ALTER TABLE app.parents RENAME COLUMN num TO count')
    assert_equal({ 'n' => 'count', 'num' => 'count' }, JSON.parse(@a.value("SELECT renamed::text FROM admin.vs_tables WHERE name = 'app.parents'")))
    @b.exec("UPDATE app.parents SET n = 7 WHERE id = '#{id}'")
    H.deliver(@b, @a)
    assert_equal '7', value(@a, 'count', id)
    assert_includes sync_keys(@a, id), 'count'

    migrate(@a, 'ALTER TABLE app.parents ADD COLUMN n integer')
    assert_equal({ 'num' => 'count' }, JSON.parse(@a.value("SELECT renamed::text FROM admin.vs_tables WHERE name = 'app.parents'")))
  end

  test 'a renamed column\'s large value from a node not migrated: the new column\'s type' do
    id = @a.value("INSERT INTO app.parents (name) VALUES ('x') RETURNING id")
    H.sync(@nodes)
    migrate(@a, 'ALTER TABLE app.parents RENAME COLUMN body TO text')
    @b.exec("UPDATE app.parents SET body = repeat('long ', 1000) WHERE id = '#{id}'") # (over the large size: sent as a blob)
    H.deliver(@b, @a)
    assert_equal 5000, @a.value("SELECT length(text) FROM app.parents WHERE id = '#{id}'").to_i
  end

  def num(node, table) = node.value("SELECT num FROM admin.vs_tables WHERE name = '#{table}'")&.to_i

  def kid(node, id) = node.value("SELECT name FROM app.kids WHERE id = '#{id}'")

  test 'a table renamed: found by its mark, its number (log, tombstones) kept; changes before it, and from a node not migrated, arrive under the new name' do
    parent = @a.value("INSERT INTO app.parents (name) VALUES ('p') RETURNING id")
    H.sync(@nodes)
    children = num(@a, 'app.children')
    early = @a.value("INSERT INTO app.children (parent_id, name) VALUES ('#{parent}', 'logged before') RETURNING id") # (not sent yet)
    migrate(@a, 'ALTER TABLE app.children RENAME TO kids')
    assert_equal children, num(@a, 'app.kids')
    assert_nil num(@a, 'app.children')
    assert_equal [ 'app.children' ], @a.value("SELECT old_names::text FROM admin.vs_tables WHERE num = #{children}").delete('{}').split(',').map { |n| "app.#{n.split('.').last}" }

    from_b = @b.value("INSERT INTO app.children (parent_id, name) VALUES ('#{parent}', 'from b') RETURNING id") # (b not migrated)
    H.deliver(@b, @a)
    assert_equal 'from b', kid(@a, from_b)
    assert_match(/app\.kids/, paused(@a, @b).message) # (b has no app.kids yet)
    [ @b, @c ].each { |node| migrate(node, 'ALTER TABLE app.children RENAME TO kids') }
    H.sync(@nodes)
    assert_equal [ 'logged before' ] * 3, @nodes.map { |node| kid(node, early) }
    assert_equal [ 'from b' ] * 3, @nodes.map { |node| kid(node, from_b) }
    @c.exec("UPDATE app.kids SET name = 'later' WHERE id = '#{early}'")
    H.sync(@nodes)
    assert_equal [ 'later' ] * 3, @nodes.map { |node| kid(node, early) }
  end

  test 'a table and its unique indexes renamed: a claim from a node not migrated, by the old names, still finds the value taken' do
    ann = SecureRandom.uuid
    peers = [ @b, @c ].map { |n| [ n.origin, R::Sql.connect(n.conninfo) ] }
    assert R::Claims.new(@a.sql, peers).claim('app.accounts', ann, { 'id' => ann, 'login' => 'ann' }).ok?
    peers.each { |_, conn| conn.close }
    @a.exec("INSERT INTO app.accounts (id, login) VALUES ('#{ann}', 'ann')")
    H.sync(@nodes)
    migrate(@a, 'ALTER TABLE app.accounts RENAME TO users; ALTER INDEX app.accounts_login RENAME TO users_login')
    assert_equal({ 'app.accounts_login' => 'app.users_login' }, JSON.parse(@a.value("SELECT renamed_indexes::text FROM admin.vs_tables WHERE name = 'app.users'")))
    id = SecureRandom.uuid
    conns = [ @a, @c ].map { |n| [ n.origin, R::Sql.connect(n.conninfo) ] }
    result = R::Claims.new(@b.sql, conns).claim('app.accounts', id, { 'id' => id, 'login' => 'Ann' }) # (b not migrated: the old names)
    assert_equal :taken, result.status
    assert_equal 'app.accounts_login', result.index
  ensure
    conns&.each { |_, conn| conn.close }
  end

  test 'a table copied with its comments (LIKE ... INCLUDING ALL) is a new table; the original keeps its number' do
    parents = num(@a, 'app.parents')
    migrate(@a, 'CREATE TABLE app.parents_copy (LIKE app.parents INCLUDING ALL)')
    assert_equal parents, num(@a, 'app.parents')
    assert_not_equal parents, num(@a, 'app.parents_copy')
    assert_equal "vue_scaffold replication table #{num(@a, 'app.parents_copy')}",
                 @a.value("SELECT col_description('app.parents_copy'::regclass, (SELECT attnum FROM pg_attribute WHERE attrelid = 'app.parents_copy'::regclass AND attname = '__vs_sync__'))")
  end

  test 'a table renamed and a new one given its old name in the same migration: the renamed keeps the number, the new is new' do
    children = num(@a, 'app.children')
    migrate(@a, 'ALTER TABLE app.children RENAME TO kids; CREATE TABLE app.children (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text)')
    assert_equal children, num(@a, 'app.kids')
    assert_not_equal children, num(@a, 'app.children')
    assert_equal 'app.children', @a.value("SELECT admin.vs_table_now('app.children')"), 'the old name is the new table\'s'
  end
end
