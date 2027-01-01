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

  test 'a column dropped: its versions go with it, whether a node applied a write to it before its drop or after (found by the check soak: kept where applied before, the rows apart for good)' do
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents ADD COLUMN extra text') }
    id = @a.value("INSERT INTO app.parents (name) VALUES ('x') RETURNING id")
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET extra = 'e2' WHERE id = '#{id}'")
    H.deliver(@b, @c) # (c applies it before its drop: a version for extra)
    migrate(@c, 'ALTER TABLE app.parents DROP COLUMN extra')
    migrate(@a, 'ALTER TABLE app.parents DROP COLUMN extra')
    H.deliver(@c, @a) # (a gets it after its drop: extra left out)
    migrate(@b, 'ALTER TABLE app.parents DROP COLUMN extra')
    H.sync(@nodes)
    @nodes.each { |node| assert_not_includes sync_keys(node, id), 'extra', node.name }
    assert_equal value(@a, '__vs_sync__', id), value(@b, '__vs_sync__', id)
    assert_equal value(@a, '__vs_sync__', id), value(@c, '__vs_sync__', id)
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

  # body text to integer, its digits (as an app's migration would: USING)
  TO_INTEGER = "ALTER TABLE app.parents ALTER COLUMN body TYPE integer USING nullif(regexp_replace(body, '\\D', '', 'g'), '')::integer"

  test 'a column\'s type changed: a value its new type can\'t take, from a node not migrated, pauses (naming it) until that node migrates; each node the value its migration made' do
    id = @a.value("INSERT INTO app.parents (name) VALUES ('x') RETURNING id")
    H.sync(@nodes)
    migrate(@a, TO_INTEGER)
    @b.exec("UPDATE app.parents SET body = 'abc7', name = 'b1' WHERE id = '#{id}'")
    @b.exec("UPDATE app.parents SET name = 'b2' WHERE id = '#{id}'")
    assert_match(/app\.parents\.body: invalid input syntax for type integer/, paused(@b, @a).message)
    [ @b, @c ].each { |node| migrate(node, TO_INTEGER) }
    H.sync(@nodes)
    assert_equal [ %w[7 b2] ] * 3, @nodes.map { |node| [ value(node, 'body', id), value(node, 'name', id) ] }
  end

  test 'a column\'s type changed the other way: a migrated node\'s value pauses a node not migrated, then on' do
    id = @a.value("INSERT INTO app.parents (name) VALUES ('x') RETURNING id")
    H.sync(@nodes)
    migrate(@a, 'ALTER TABLE app.parents ALTER COLUMN n TYPE text')
    @a.exec("UPDATE app.parents SET n = 'five' WHERE id = '#{id}'")
    assert_match(/app\.parents\.n:/, paused(@a, @b).message)
    [ @b, @c ].each { |node| migrate(node, 'ALTER TABLE app.parents ALTER COLUMN n TYPE text') }
    H.sync(@nodes)
    assert_equal %w[five five five], @nodes.map { |node| value(node, 'n', id) }
  end

  test 'a value logged before every node migrated, for a node away meanwhile: sent as the sender\'s migration made it, or not at all once written again' do
    one = @a.value("INSERT INTO app.parents (name) VALUES ('one') RETURNING id")
    two = @a.value("INSERT INTO app.parents (name) VALUES ('two') RETURNING id")
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET body = 'abc7' WHERE id = '#{one}'")
    @b.exec("UPDATE app.parents SET body = 'x1' WHERE id = '#{two}'")
    @b.exec("UPDATE app.parents SET name = 'kept', body = 'x2' WHERE id = '#{two}'")
    H.deliver(@b, @a) # (c away)
    @nodes.each { |node| migrate(node, TO_INTEGER) }
    assert_equal 0, @b.value("SELECT count(*) FROM admin.vs_changes WHERE tbl = #{num(@b, 'app.parents')} AND vals ? (SELECT attnum::text FROM pg_attribute WHERE attrelid = 'app.parents'::regclass AND attname = 'body')").to_i
    H.sync(@nodes)
    assert_equal [ %w[7 2 kept] ] * 3, @nodes.map { |node| [ value(node, 'body', one), value(node, 'body', two), value(node, 'name', two) ] }
  end

  test 'a large transaction from a node not migrated: its staged parts taken again from the start once it has' do
    ids = 4.times.map { |i| @a.value("INSERT INTO app.parents (name) VALUES ('p#{i}') RETURNING id") }
    H.sync(@nodes)
    migrate(@a, TO_INTEGER)
    @b.exec("UPDATE app.parents SET body = 'r' || name") # (one transaction, sent in parts of 2)
    assert_match(/app\.parents\.body/, assert_raises(R::Refused) { H.deliver(@b, @a, large: 3, part: 2) }.message)
    assert_equal 0, @a.value('SELECT count(*) FROM admin.vs_staging').to_i
    [ @b, @c ].each { |node| migrate(node, TO_INTEGER) }
    H.deliver(@b, @a, large: 3, part: 2)
    assert_equal %w[0 1 2 3], ids.map { |id| value(@a, 'body', id) }
  end

  test 'a change held here (its parent not arrived) with a value its column can\'t take: paused, never held so' do
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.children ADD COLUMN rank text') }
    parent = @c.value("INSERT INTO app.parents (name) VALUES ('from c') RETURNING id")
    H.deliver(@c, @b)
    migrate(@a, 'ALTER TABLE app.children ALTER COLUMN rank TYPE integer USING rank::integer')
    @b.exec("INSERT INTO app.children (parent_id, name, rank) VALUES ('#{parent}', 'kid', 'first')")
    assert_match(/app\.children\.rank/, paused(@b, @a).message)
    assert_equal 0, @a.value('SELECT count(*) FROM admin.vs_held').to_i
    [ @b, @c ].each { |node| migrate(node, 'ALTER TABLE app.children ALTER COLUMN rank TYPE integer USING nullif(regexp_replace(rank, \'\\D\', \'\', \'g\'), \'\')::integer') }
    H.sync(@nodes)
    assert_equal [ 1 ] * 3, @nodes.map { |node| node.value('SELECT count(*) FROM app.children').to_i }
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

  # ---- a migration attaches the tables it changed, in its own transaction ----

  # node's migration as Replication::Migrating makes a Rails one: the change
  # and its tables' attach committed together
  def migrating(node, sql)
    node.exec('BEGIN')
    R.migrating(node.sql, schemas: %w[app], local_columns: LOCAL) { node.exec("SET LOCAL vs.capture = 'off'; #{sql}") }
    node.exec('COMMIT')
  end

  def trigger(node, table) = node.value("SELECT oid FROM pg_trigger WHERE tgrelid = '#{table}'::regclass AND tgname = 'zz_vs_replicate'").to_i

  test 'a column renamed or dropped: the app\'s writes to its table go on the moment the migration commits (found: refused until db:migrate\'s attach)' do
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents ADD COLUMN extra text') }
    # the change alone, its attach later: the capture trigger names the column
    @a.exec("SET vs.capture = 'off'; ALTER TABLE app.parents RENAME COLUMN extra TO extra2; RESET vs.capture")
    assert_raises(PG::UndefinedColumn) { @a.exec("INSERT INTO app.parents (name) VALUES ('refused')") }
    R.attach_all!(@a.sql, schemas: %w[app], local_columns: LOCAL)
    # with its attach: the app's connection writes at once
    app = R::Sql.connect(@b.conninfo)
    migrating(@b, 'ALTER TABLE app.parents RENAME COLUMN extra TO extra2')
    renamed = app.select_value("INSERT INTO app.parents (name, extra2) VALUES ('on b', 'r') RETURNING id")
    migrating(@c, 'ALTER TABLE app.parents RENAME COLUMN extra TO extra2')
    migrating(@a, 'ALTER TABLE app.parents DROP COLUMN extra2')
    dropped = R::Sql.connect(@a.conninfo).then { |c| c.select_value("INSERT INTO app.parents (name) VALUES ('after the drop') RETURNING id").tap { c.close } }
    [ @b, @c ].each { |node| migrating(node, 'ALTER TABLE app.parents DROP COLUMN extra2') }
    H.sync(@nodes)
    @nodes.each do |node|
      assert_equal 'on b', value(node, 'name', renamed)
      assert_equal 'after the drop', value(node, 'name', dropped)
    end
  ensure
    app&.close
  end

  test 'a delivery arriving while a rename migration runs: waits for its commit, then by the new names (found by the check soak: read the names before, wrote by the old after; the value lost, its version under the old name)' do
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents ADD COLUMN extra text') }
    id = @a.value("INSERT INTO app.parents (name) VALUES ('x') RETURNING id")
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET extra = 'from b' WHERE id = '#{id}'") # (b not migrated yet)
    @c.exec('BEGIN')
    R.migrating(@c.sql, schemas: %w[app], local_columns: LOCAL) { @c.exec("SET LOCAL vs.capture = 'off'; ALTER TABLE app.parents RENAME COLUMN extra TO extra2") }
    delivery = Thread.new { H.deliver(@b, @c) }
    sleep 1
    assert delivery.alive?, 'waiting for the migration'
    @c.exec('COMMIT')
    delivery.join
    assert_equal 'from b', value(@c, 'extra2', id)
    assert_includes sync_keys(@c, id), 'extra2'
    [ @a, @b ].each { |node| migrating(node, 'ALTER TABLE app.parents RENAME COLUMN extra TO extra2') }
    H.sync(@nodes)
    assert_equal [ H.snapshot(@a) ] * 3, @nodes.map { |node| H.snapshot(node) }
    assert_equal [ 'from b' ] * 3, @nodes.map { |node| value(node, 'extra2', id) }
  end

  test 'only the tables the migration changed are attached (the others\' triggers untouched: no lock held on them); a new one attached with it' do
    parents = trigger(@a, 'app.parents')
    children = trigger(@a, 'app.children')
    migrating(@a, 'ALTER TABLE app.children ADD COLUMN note text; CREATE TABLE app.extras (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text)')
    assert_equal parents, trigger(@a, 'app.parents')
    assert_not_equal children, trigger(@a, 'app.children')
    assert_operator trigger(@a, 'app.extras'), :>, 0
    assert_equal 1, @a.value("SELECT count(*) FROM admin.vs_tables WHERE name = 'app.extras'").to_i
    assert_equal parents, trigger(@a, 'app.parents').tap { migrating(@a, 'SELECT 1') }, 'no change: nothing attached'
  end

  test 'through a Rails migration (Migrating, prepended when replication is on): its change and its table\'s attach in its transaction' do
    verbose = ActiveRecord::Migration.verbose
    ActiveRecord::Migration.verbose = false
    migration = Class.new(ActiveRecord::Migration[8.1]) do
      prepend VueScaffold::Replication::Migrating
      def up = execute("SET LOCAL vs.capture = 'off'; ALTER TABLE app.children ADD COLUMN note text")
    end.new
    children = trigger(@a, 'app.children')
    @a.exec('BEGIN')
    migration.exec_migration(@a.sql, :up)
    @a.exec('COMMIT')
    assert_not_equal children, trigger(@a, 'app.children')
    assert @a.value("SELECT admin.vs_attnums((SELECT num FROM admin.vs_tables WHERE name = 'app.children')) ? 'note'"), 'the new column attached'
  ensure
    ActiveRecord::Migration.verbose = verbose
  end

  test 'a copy restored after a column was dropped: its columns numbered anew, nothing taken for renamed, each row\'s versions where they were (found: every later column moved one along)' do
    migrate(@a, 'ALTER TABLE app.parents ADD COLUMN gone text, ADD COLUMN extra_a text, ADD COLUMN extra_b text')
    id = @a.value("INSERT INTO app.parents (name, extra_a, extra_b) VALUES ('x', 'a1', 'b1') RETURNING id")
    @a.exec("UPDATE app.parents SET extra_a = 'a2' WHERE id = '#{id}'")
    migrate(@a, 'ALTER TABLE app.parents DROP COLUMN gone')
    sync = value(@a, '__vs_sync__', id)
    copy = 'vs_rep_restored_copy'
    H.drop(copy)
    dump = File.join(Dir.tmpdir, "#{copy}-#{Process.pid}.dump")
    system('pg_dump', '-Fc', *R.copy_skip_data.map { |t| "--exclude-table-data=#{t}" }, '-f', dump, '-d', H.conninfo(@a.db), exception: true)
    H.admin.execute("CREATE DATABASE #{copy}")
    system('pg_restore', '--no-owner', '--exit-on-error', '-d', H.conninfo(copy), dump, exception: true)
    conn = R::Sql.connect(H.conninfo(copy))
    attnum = ->(c, col) { c.select_value("SELECT attnum FROM pg_attribute WHERE attrelid = 'app.parents'::regclass AND attname = '#{col}'").to_i }
    assert_operator attnum.(conn, 'extra_a'), :<, attnum.(@a.sql, 'extra_a'), 'the copy numbers its columns anew'
    conn.execute('BEGIN')
    R.migrating(conn, schemas: %w[app], local_columns: LOCAL) { conn.execute("SET LOCAL vs.capture = 'off'; ALTER TABLE app.parents ADD COLUMN later text") }
    conn.execute('COMMIT')
    R.attach_all!(conn, schemas: %w[app], local_columns: LOCAL)
    assert_equal JSON.parse(sync), JSON.parse(conn.select_value("SELECT __vs_sync__::text FROM app.parents WHERE id = '#{id}'"))
    assert_equal({}, JSON.parse(conn.select_value("SELECT renamed::text FROM admin.vs_tables WHERE name = 'app.parents'")))
    names = JSON.parse(conn.select_value("SELECT attnames::text FROM admin.vs_tables WHERE name = 'app.parents'"))
    assert_equal 'extra_a', names[attnum.(conn, 'extra_a').to_s]
    assert_equal 'later', names[attnum.(conn, 'later').to_s]
  ensure
    conn&.close
    H.drop(copy) if copy
    FileUtils.rm_f(dump) if dump
  end

  test 'a node joined from a restored copy (columns numbered anew): its own writes and those it receives logged by its numbers (found by the soak: the copy\'s generated functions kept the source\'s until a migration, a value sent as another column)' do
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents ADD COLUMN gone text, ADD COLUMN extra_a text, ADD COLUMN extra_n bigint') }
    @nodes.each { |node| migrate(node, 'ALTER TABLE app.parents DROP COLUMN gone') }
    ids = [ @a, @b ].map { |node| node.value("INSERT INTO app.parents (name) VALUES ('#{node.name}') RETURNING id") }
    H.sync(@nodes)
    db = "#{H::PREFIX}_d"
    H.drop(db)
    dump = File.join(Dir.tmpdir, "#{db}-#{Process.pid}.dump")
    system('pg_dump', '-Fc', *R.copy_skip_data.map { |t| "--exclude-table-data=#{t}" }, '-f', dump, '-d', H.conninfo(@a.db), exception: true)
    H.admin.execute("CREATE DATABASE #{db}")
    system('pg_restore', '--no-owner', '--exit-on-error', '-d', H.conninfo(db), dump, exception: true)
    d = H.join(H::Node.new(name: 'd', db: db, conninfo: H.conninfo(db), sql: R::Sql.connect(H.conninfo(db))), @a)
    @nodes << d
    attnum = ->(node, col) { node.value("SELECT attnum FROM pg_attribute WHERE attrelid = 'app.parents'::regclass AND attname = '#{col}'").to_i }
    assert_operator attnum.(d, 'extra_a'), :<, attnum.(@a, 'extra_a'), 'the copy numbers its columns anew'
    d.exec("UPDATE app.parents SET extra_a = 'by d' WHERE id = '#{ids.first}'")
    @b.exec("UPDATE app.parents SET extra_a = 'by b' WHERE id = '#{ids.last}'")
    H.sync(@nodes)
    @nodes.each do |node|
      assert_equal [ 'by d', nil ], [ value(node, 'extra_a', ids.first), value(node, 'extra_n', ids.first) ], node.name
      assert_equal [ 'by b', nil ], [ value(node, 'extra_a', ids.last), value(node, 'extra_n', ids.last) ], node.name
    end
    assert_equal [ [ attnum.(d, 'extra_a').to_s ] ] * 2,
                 d.rows("SELECT array_to_string(cols, ',') FROM admin.vs_changes WHERE id IN ('#{ids.join("', '")}') AND op = 'U' ORDER BY origin").map { |row| [ row.first.split(',').reject { |c| c == attnum.(d, 'updated_at').to_s }.join ] }
  ensure
    FileUtils.rm_f(dump) if dump
  end
end
