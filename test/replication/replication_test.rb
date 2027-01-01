require 'test_helper'
require_relative 'harness'

# Replication, phase 1 (docs/design/replication.md): capture, delivery,
# applying by the conflict rules, convergence. Nodes are databases on the
# test server; delivery is driven by hand so every order can be tested.
class ReplicationTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) unless ENV['KEEP'] }

  def insert_parent(node, name: 'p', n: 1, body: nil, id: nil)
    node.value(<<~SQL)
      INSERT INTO app.parents (#{id ? 'id, ' : ''}name, n, body) VALUES (#{id ? "'#{id}', " : ''}#{node.sql.quote(name)}, #{n}, #{node.sql.quote(body)}) RETURNING id
    SQL
  end

  def parent(node, id) = node.rows("SELECT name, n, body, child_count FROM app.parents WHERE id = '#{id}'").first

  test 'an insert reaches the other nodes, with its versions' do
    id = insert_parent(@a, name: 'Apollo', n: 7)
    H.sync(@nodes)
    assert_equal [ 'Apollo', '7', nil, '0' ], parent(@b, id)
    assert_equal H.snapshot(@a), H.snapshot(@b)
    assert_equal H.snapshot(@a), H.snapshot(@c)
  end

  test 'an update logs only the columns that changed, and an unchanged update nothing' do
    id = insert_parent(@a, name: 'Apollo', n: 7)
    @a.exec("UPDATE app.parents SET n = 8 WHERE id = '#{id}'")
    @a.exec("UPDATE app.parents SET n = 8 WHERE id = '#{id}'") # updated_at changes (the app's trigger): logged
    before = @a.value('SELECT count(*) FROM admin.vs_changes').to_i
    @a.exec('ALTER TABLE app.parents DISABLE TRIGGER a_touch') # (it would change updated_at: a real change)
    @a.exec("UPDATE app.parents SET child_count = 5 WHERE id = '#{id}'") # a local column only
    assert_equal before, @a.value('SELECT count(*) FROM admin.vs_changes').to_i
    cols = @a.rows("SELECT cols FROM admin.vs_changes WHERE op = 'U' ORDER BY n").map(&:first)
    names = @a.rows("SELECT attnum, attname FROM pg_attribute WHERE attrelid = 'app.parents'::regclass AND attnum > 0").to_h
    assert_equal %w[n updated_at], PG::TextDecoder::Array.new.decode(cols.first).map { |num| names[num] }.sort
    H.sync(@nodes)
    assert_equal [ 'Apollo', '8', nil, '0' ], parent(@c, id)
  end

  test 'different columns changed on two nodes both survive; the same column: the later write' do
    id = insert_parent(@a, name: 'Apollo', n: 1)
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET name = 'Apollo 11' WHERE id = '#{id}'")
    @b.exec("UPDATE app.parents SET n = 2 WHERE id = '#{id}'")
    sleep 0.002
    @c.exec("UPDATE app.parents SET n = 3 WHERE id = '#{id}'") # later than b's
    H.sync(@nodes)
    @nodes.each { |node| assert_equal [ 'Apollo 11', '3' ], parent(node, id).first(2), node.name }
    assert_equal H.snapshot(@a), H.snapshot(@b)
    assert_equal H.snapshot(@a), H.snapshot(@c)
    assert @nodes.any? { |node| node.value("SELECT count(*) FROM admin.vs_conflicts WHERE kind = 'overwritten'").to_i.positive? }
  end

  test 'a clock moved back (vs.clock_offset_ms, for drift tests): seen writes still lose; a peer measured ahead, its later concurrent write wins (the floor); all converge' do
    @b.exec("SET vs.clock_offset_ms = '-60000'") # b a minute behind
    id = insert_parent(@a, name: 'Apollo', n: 1)
    H.sync(@nodes)
    @b.exec("UPDATE app.parents SET name = 'Apollo 11' WHERE id = '#{id}'") # after a's insert, which b has seen
    behind = @b.value("SELECT extract(epoch FROM now() - max(at)) FROM admin.vs_transactions WHERE origin = #{@b.origin}").to_f
    assert_in_delta 60, behind, 5, "b's commits stamped a minute behind"
    # concurrent: b's write is the later one, its clock a minute earlier; but
    # b measured a in the sync (a's clock a minute ahead of its own): it
    # stamps no earlier than a's clock, and its later write wins (design §5.1;
    # before the floor, a's earlier one did)
    assert_in_delta 60_000, VueScaffold::Replication::Clock.lead(@b.sql), 100
    @a.exec("UPDATE app.parents SET n = 2 WHERE id = '#{id}'")
    sleep 0.002
    @b.exec("UPDATE app.parents SET n = 3 WHERE id = '#{id}'")
    H.sync(@nodes)
    @nodes.each { |node| assert_equal [ 'Apollo 11', '3' ], parent(node, id).first(2), node.name }
    assert_equal H.snapshot(@a), H.snapshot(@b)
    assert_equal H.snapshot(@a), H.snapshot(@c)
  end

  test 'a write made after seeing another wins, even when that one carries a clock far ahead' do
    id = insert_parent(@a, n: 1)
    H.sync(@nodes)
    # as if b's clock had been an hour fast when it wrote n
    ahead = @a.value('SELECT admin.vs_now() + ((3600 * 1000)::bigint << 20)').to_i | @b.origin
    @nodes.each do |node|
      node.sql.transaction do
        node.exec("SET LOCAL vs.applying = 'on'")
        node.exec("UPDATE app.parents SET n = 2, __vs_sync__ = __vs_sync__ || jsonb_build_object('n', #{ahead}, '~', #{ahead}) WHERE id = '#{id}'")
      end
    end
    @a.exec("UPDATE app.parents SET n = 3 WHERE id = '#{id}'") # after the row's newest version, not the clock
    H.sync(@nodes)
    @nodes.each { |node| assert_equal '3', parent(node, id)[1], node.name }
  end

  test 'a delete wins over a concurrent update; a later re-insert (a restore) wins over the delete' do
    id = insert_parent(@a, name: 'Apollo')
    H.sync(@nodes)
    @a.exec("DELETE FROM app.parents WHERE id = '#{id}'")
    sleep 0.002
    @b.exec("UPDATE app.parents SET name = 'Apollo 11' WHERE id = '#{id}'") # later, but delete wins
    H.sync(@nodes)
    @nodes.each { |node| assert_nil parent(node, id), node.name }

    insert_parent(@c, name: 'Restored', id: id) # c has the tombstone: the restore is newer
    H.sync(@nodes)
    @nodes.each { |node| assert_equal 'Restored', parent(node, id)&.first, node.name }
    assert_equal H.snapshot(@a), H.snapshot(@b)
  end

  test 'an update arriving before its insert is held, then applied' do
    id = insert_parent(@a, name: 'Apollo')
    H.deliver(@a, @b)                       # b has it, c doesn't yet
    @b.exec("UPDATE app.parents SET n = 9 WHERE id = '#{id}'")
    H.deliver(@b, @c)                       # b's update reaches c first
    assert_equal 1, @c.value('SELECT count(*) FROM admin.vs_held').to_i
    H.deliver(@a, @c)
    assert_equal 0, @c.value('SELECT count(*) FROM admin.vs_held').to_i
    assert_equal %w[Apollo 9], parent(@c, id).first(2)
    H.sync(@nodes)
    assert_equal H.snapshot(@a), H.snapshot(@c)
  end

  test 'children follow their parents; counters stay right on each node; a cascade is each node\'s own' do
    pid = insert_parent(@a, name: 'Apollo')
    @a.exec("INSERT INTO app.children (parent_id, name) VALUES ('#{pid}', 'x'), ('#{pid}', 'y')")
    H.sync(@nodes)
    @nodes.each { |node| assert_equal '2', parent(node, pid)[3], node.name }
    @b.exec("INSERT INTO app.children (parent_id, name) VALUES ('#{pid}', 'z')")
    @c.exec("INSERT INTO app.children (parent_id, name) VALUES ('#{pid}', 'w')")
    H.sync(@nodes)
    @nodes.each { |node| assert_equal '4', parent(node, pid)[3], node.name }
    @a.exec("DELETE FROM app.parents WHERE id = '#{pid}'")
    H.sync(@nodes)
    @nodes.each { |node| assert_equal '0', node.value('SELECT count(*) FROM app.children'), node.name }
  end

  test 'an app trigger can\'t make nodes differ: an applied row is exactly the change' do
    id = insert_parent(@a, name: 'Apollo')
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET name = 'Apollo 11' WHERE id = '#{id}'")
    H.sync(@nodes)
    stamps = @nodes.map { |node| node.value("SELECT updated_at FROM app.parents WHERE id = '#{id}'") }
    assert_equal 1, stamps.uniq.size, stamps.inspect
  end

  test 'large values are read from the row and sent as blobs; a later write carries its own' do
    big = 'x' * 50_000
    id = insert_parent(@a, name: 'Apollo', body: big)
    assert_nil @a.value("SELECT c.vals->>(SELECT attnum::text FROM pg_attribute WHERE attrelid = 'app.parents'::regclass AND attname = 'body') FROM admin.vs_changes c JOIN admin.vs_tables t ON t.num = c.tbl WHERE t.name = 'app.parents'")
    @a.exec("UPDATE app.parents SET body = '#{'y' * 40_000}' WHERE id = '#{id}'")
    @a.exec("UPDATE app.parents SET tags = '#{JSON.generate('k' => 'v' * 5000)}' WHERE id = '#{id}'")
    H.sync(@nodes)
    @nodes.each do |node|
      assert_equal 'y' * 40_000, node.value("SELECT body FROM app.parents WHERE id = '#{id}'"), node.name
      assert_equal 'v' * 5000, node.value("SELECT tags->>'k' FROM app.parents WHERE id = '#{id}'"), node.name
    end
    assert_equal H.snapshot(@a), H.snapshot(@b)
  end

  test 'a large value is never sent with another life of its row' do
    id = insert_parent(@a, name: 'first', body: 'a' * 10_000)
    @a.exec("UPDATE app.parents SET body = '#{'b' * 10_000}' WHERE id = '#{id}'")
    @a.exec("DELETE FROM app.parents WHERE id = '#{id}'")
    insert_parent(@a, name: 'restored', body: 'c' * 10_000, id: id)
    peer = VueScaffold::Replication::Sql.connect(@b.conninfo)
    sender = VueScaffold::Replication::Sender.new(@a.sql, peer, peer_origin: @b.origin)
    sent = []
    sender.define_singleton_method(:apply) { |batch, blobs| sent.concat(batch['txs'].flat_map { |tx| tx['changes'] }); super(batch, blobs) }
    sender.hello!
    sender.deliver!
    peer.close
    assert_equal %w[D I], sent.map { |c| c['op'] }, 'the first life\'s insert and update are skipped (its row is gone)'
    assert_equal [ 'restored', 'c' * 10_000 ], @b.rows("SELECT name, body FROM app.parents WHERE id = '#{id}'").first
  end

  # A sender of large transactions in parts of 20 (beyond 50 changes) that
  # loses its connection after `parts` parts; returns the parts it sent.
  def deliver_parts(from, to, stop_after: nil, relay_after: VueScaffold::Replication::Sender::RELAY_AFTER)
    peer = VueScaffold::Replication::Sql.connect(to.conninfo)
    sender = VueScaffold::Replication::Sender.new(from.sql, peer, peer_origin: to.origin, large: 50, part: 20, relay_after: relay_after)
    parts = []
    sender.define_singleton_method(:apply) do |batch, blobs|
      raise PG::ConnectionBad, 'cut' if stop_after && parts.size >= stop_after
      parts << batch['txs'].first['part']
      super(batch, blobs)
    end
    sender.hello!
    sender.deliver!
    parts
  rescue PG::ConnectionBad
    parts
  ensure
    peer&.close
  end

  test 'a large transaction arrives in parts and is applied all at once; a cut resumes where it stopped' do
    @a.exec("INSERT INTO app.parents (name, n) SELECT 'p' || g, g FROM generate_series(1, 120) g")
    assert_equal 120, @a.value('SELECT size FROM admin.vs_transactions ORDER BY seq DESC LIMIT 1').to_i
    parts = deliver_parts(@a, @b, stop_after: 2)
    assert_equal [ 0, 20 ], parts.map { |p| p['at'] }
    assert_equal '0', @b.value('SELECT count(*) FROM app.parents'), 'nothing visible before the last part'
    assert_equal [ %w[40 120] ], @b.rows('SELECT received, total FROM admin.vs_staging')
    parts = deliver_parts(@a, @b)
    assert_equal [ 40, 60, 80, 100 ], parts.map { |p| p['at'] }, 'resumed after what the peer held'
    assert_equal '120', @b.value('SELECT count(*) FROM app.parents')
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_staging')
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_staged')
    H.sync(@nodes)
    assert_equal H.snapshot(@a), H.snapshot(@b)
    assert_equal H.snapshot(@a), H.snapshot(@c)
  end

  # (found by the soak test: a rejoined node's database lost again while one
  # of its large transactions was on its way left the parts a peer had
  # staged there for good, and the cluster never converged)
  test 'a large transaction in part from a node now gone, held by no node: dropped' do
    n = VueScaffold::Replication::Node
    @a.exec("INSERT INTO app.parents (name, n) SELECT 'p' || g, g FROM generate_series(1, 120) g")
    deliver_parts(@a, @b, stop_after: 2)
    assert_equal [ %w[40 120] ], @b.rows('SELECT received, total FROM admin.vs_staging')
    assert_equal 0, n.drop_unfinishable!(@b.sql), 'its node active: the rest may still come'
    n.remove!(@b.sql, 'a') # (a's database lost: gone, as a rejoin under a new origin marks it)
    assert_equal 1, n.drop_unfinishable!(@b.sql)
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_staging')
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_staged')
    assert_equal '0', @b.value('SELECT count(*) FROM app.parents'), 'nothing of it applied'
  end

  test 'a large transaction in part from a node now gone, held whole by another: kept, and the rest sent by it' do
    n = VueScaffold::Replication::Node
    @a.exec("INSERT INTO app.parents (name, n) SELECT 'p' || g, g FROM generate_series(1, 120) g")
    deliver_parts(@a, @b, stop_after: 2)
    deliver_parts(@a, @c)
    peer = VueScaffold::Replication::Sql.connect(@c.conninfo)
    VueScaffold::Replication::Sender.new(@b.sql, peer, peer_origin: @c.origin).hello! # (b learns c's positions)
    peer.close
    n.remove!(@b.sql, 'a')
    assert_equal 0, n.drop_unfinishable!(@b.sql), 'c holds it'
    assert_equal [ %w[40 120] ], @b.rows('SELECT received, total FROM admin.vs_staging')
    deliver_parts(@c, @b, relay_after: 0) # (relayed: a's, from c)
    assert_equal '120', @b.value('SELECT count(*) FROM app.parents')
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_staging')
  end

  test 'a splittable large transaction is applied part by part' do
    @a.sql.transaction do
      @a.exec("SET LOCAL vs.splittable = 'on'")
      @a.exec("INSERT INTO app.parents (name, n) SELECT 'p' || g, g FROM generate_series(1, 120) g")
    end
    deliver_parts(@a, @b, stop_after: 2)
    assert_equal '40', @b.value('SELECT count(*) FROM app.parents'), 'its first parts are visible'
    deliver_parts(@a, @b)
    assert_equal '120', @b.value('SELECT count(*) FROM app.parents')
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_staging')
  end

  test 'large and small transactions mixed arrive in order, and are relayed whole' do
    id = insert_parent(@a, name: 'before')
    @a.exec("INSERT INTO app.parents (name, n) SELECT 'p' || g, g FROM generate_series(1, 75) g")
    @a.exec("UPDATE app.parents SET name = 'after' WHERE id = '#{id}'")
    deliver_parts(@a, @b)
    assert_equal '76', @b.value('SELECT count(*) FROM app.parents')
    assert_equal 'after', @b.value("SELECT name FROM app.parents WHERE id = '#{id}'")
    assert_equal @a.value("SELECT max(seq) FROM admin.vs_transactions WHERE origin = #{@a.origin}"), @b.value("SELECT seq FROM admin.vs_positions WHERE origin = #{@a.origin}")
    # b's relay copy of a's large transaction is whole: c can get it from b
    assert_equal '75', @b.value("SELECT size FROM admin.vs_transactions WHERE origin = #{@a.origin} AND size > 1")
    H.sync(@nodes)
    assert_equal H.snapshot(@a), H.snapshot(@c)
  end

  test 'a node a migration ahead fills its new column with its default when an older node inserts' do
    @b.exec('ALTER TABLE app.parents ADD COLUMN rank integer NOT NULL DEFAULT 5')
    VueScaffold::Replication.attach_all!(@b.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    id = insert_parent(@a, name: 'Apollo')
    H.deliver(@a, @b)
    assert_equal %w[Apollo 5], @b.rows("SELECT name, rank FROM app.parents WHERE id = '#{id}'").first
  end

  # Found by the soak test (a column added by each rolling deploy): past 50
  # columns, every insert into the table was refused ("cannot pass more than
  # 100 arguments to a function": the insert logged its row in one call).
  test 'a table of many columns replicates: inserts, updates, column groups' do
    columns = (1..120).map { |i| "c#{i} text" }.join(', ')
    @nodes.each do |node|
      node.exec("CREATE TABLE app.wide (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), #{columns})")
      VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] },
                                                     column_groups: { 'app.wide' => [ (1..60).map { |i| "c#{i}" } ] })
    end
    values = (1..120).map { |i| "'v#{i}'" }.join(', ')
    id = @a.value("INSERT INTO app.wide (#{(1..120).map { |i| "c#{i}" }.join(', ')}) VALUES (#{values}) RETURNING id")
    @a.exec("UPDATE app.wide SET c1 = 'x', c90 = 'y' WHERE id = '#{id}'")
    H.sync(@nodes)
    row = ->(node) { node.rows("SELECT to_jsonb(w) - 'id', __vs_sync__::text FROM app.wide w WHERE id = '#{id}'") }
    assert_equal 'x', JSON.parse(row[@c].dig(0, 0))['c1']
    assert_equal row[@a], row[@b]
    assert_equal row[@a], row[@c]
  end

  # Found in postgrid (admin.translations.code -> admin.languages.code): the
  # gem took every foreign key for one to the parent's id, and every insert
  # into such a table failed (uuid = character varying). A key to another
  # column is left to fk_guard: a child arriving before its parent is held.
  test 'a foreign key to a column other than id: writes, replicates, waits for its parent' do
    @nodes.each do |node|
      node.exec(<<~SQL)
        CREATE TABLE app.langs (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), code text NOT NULL UNIQUE);
        CREATE TABLE app.words (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), code text NOT NULL REFERENCES app.langs (code) ON DELETE CASCADE, word text);
        CREATE INDEX words_code ON app.words (code);
      SQL
      VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] },
                                                     unique_opt_out: { 'app.langs' => :all })
    end
    assert_equal 't', @a.value("SELECT fk_guard FROM admin.vs_tables WHERE name = 'app.words'")
    @a.exec("INSERT INTO app.langs (code) VALUES ('vi')")
    @a.exec("INSERT INTO app.words (code, word) VALUES ('vi', 'xin chào')")
    H.sync(@nodes)
    @nodes.each { |node| assert_equal [ [ 'vi', 'xin chào' ] ], node.rows('SELECT code, word FROM app.words'), node.name }
    # b's word for a language from c that hasn't reached a yet: held, then applied
    @c.exec("INSERT INTO app.langs (code) VALUES ('pi')")
    H.deliver(@c, @b)
    @b.exec("INSERT INTO app.words (code, word) VALUES ('pi', 'dhamma')")
    H.deliver(@b, @a)
    assert_equal '0', @a.value("SELECT count(*) FROM app.words WHERE code = 'pi'")
    H.sync(@nodes)
    @nodes.each { |node| assert_equal [ [ 'pi', 'dhamma' ], [ 'vi', 'xin chào' ] ], node.rows('SELECT code, word FROM app.words ORDER BY code'), node.name }
    assert_equal '0', @a.value('SELECT count(*) FROM admin.vs_held')
  end

  test 'a node cut off from an origin gets its changes relayed by another node' do
    id = insert_parent(@a, name: 'Apollo', body: 'x' * 10_000)
    H.deliver(@a, @b)                                   # a reaches b, but not c
    assert_equal 0, H.deliver(@b, @c, relay_after: 3600), 'not yet: c may still reach a'
    assert_nil parent(@c, id)
    assert_equal 1, H.deliver(@b, @c, relay_after: 0)  # c has lacked them long enough
    assert_equal [ 'Apollo', '1', 'x' * 10_000, '0' ], parent(@c, id)
    assert_equal 0, H.deliver(@a, @c), 'a has nothing more to give c (skipped by position)'
    H.sync(@nodes)
    assert_equal H.snapshot(@a), H.snapshot(@c)
  end

  test 'an origin lost after reaching one node: the others get its changes from that node' do
    id = insert_parent(@a, name: 'Apollo')
    @a.exec("UPDATE app.parents SET n = 2 WHERE id = '#{id}'")
    H.deliver(@a, @b)
    @a.sql.close                                        # a is gone for good
    H.drop(@a.db)
    H.deliver(@b, @c, relay_after: 0)
    assert_equal %w[Apollo 2], parent(@c, id).first(2)
    @nodes = [ @b, @c ]
  end

  test 'an upsert logs what it did: an update when the row exists, nothing when it does nothing' do
    id = insert_parent(@a, name: 'Apollo')
    before = @a.value('SELECT count(*) FROM admin.vs_changes').to_i
    @a.exec("INSERT INTO app.parents (id, name) VALUES ('#{id}', 'Apollo 11') ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name")
    @a.exec("INSERT INTO app.parents (id, name) VALUES ('#{id}', 'ignored') ON CONFLICT (id) DO NOTHING")
    assert_equal [ 'U' ], @a.rows("SELECT op FROM admin.vs_changes ORDER BY n OFFSET #{before}").flatten
    H.sync(@nodes)
    @nodes.each { |node| assert_equal 'Apollo 11', parent(node, id).first, node.name }
    assert_equal H.snapshot(@a), H.snapshot(@b)
  end

  test 'transactions are sent in commit order, none skipped (concurrent writers)' do
    threads = 4.times.map do |i|
      Thread.new do
        sql = VueScaffold::Replication::Sql.connect(@a.conninfo)
        20.times do |j|
          sql.transaction do
            sql.execute("INSERT INTO app.parents (name, n) VALUES ('t#{i}', #{j})")
            sleep(rand * 0.003)
          end
        end
      ensure
        sql&.close
      end
    end
    deliveries = Thread.new { 30.times { H.deliver(@a, @b); sleep 0.005 } }
    threads.each(&:join)
    deliveries.join
    H.deliver(@a, @b)
    seqs = @a.rows("SELECT t.seq FROM admin.vs_transactions t WHERE t.origin = #{@a.origin} AND EXISTS (SELECT 1 FROM admin.vs_changes c JOIN admin.vs_tables b ON b.num = c.tbl WHERE c.origin = t.origin AND c.xid = t.xid AND b.name = 'app.parents') ORDER BY seq").flatten.map(&:to_i)
    assert_equal 80, seqs.size
    assert_equal '80', @b.value('SELECT count(*) FROM app.parents')
  end

  test 'a write on a node that is not active is refused (VS503)' do
    @a.exec("UPDATE admin.vs_state SET state = 'stopped', reason = 'restored from a backup'")
    error = assert_raises(PG::Error) { insert_parent(@a) }
    assert_match(/does not accept writes/, error.message)
  end

  test 'random concurrent writes on three nodes, delivered in random orders, converge' do
    rng = Random.new(ENV.fetch('SEED', 1).to_i)
    ids = []
    deleted = []
    ENV.fetch('OPS', 300).to_i.times do
      node = @nodes.sample(random: rng)
      existing = node.rows('SELECT id FROM app.parents').flatten
      case rng.rand(10)
      when 0..2 then ids << insert_parent(node, name: "p#{rng.rand(1000)}", n: rng.rand(100))
      when 3..5
        id = existing.sample(random: rng)
        low = rng.rand(5)
        set = [ "name = 'u#{rng.rand(1000)}'", "n = #{rng.rand(100)}", "tags = '{\"k\": #{rng.rand(9)}}'", "name = 'v#{rng.rand(9)}', n = #{rng.rand(9)}",
                "prefs = coalesce(prefs, '{}') || '{\"p#{rng.rand(4)}\": #{rng.rand(9)}}'", "prefs = coalesce(prefs, '{}') - 'p#{rng.rand(4)}'",
                "starts_on = #{low}, ends_on = #{low + rng.rand(5)}", "ends_on = greatest(coalesce(starts_on, 0), #{rng.rand(9)})" ].sample(random: rng)
        node.exec("UPDATE app.parents SET #{set} WHERE id = '#{id}'") if id
      when 6
        id = existing.sample(random: rng)
        if id
          node.exec("DELETE FROM app.parents WHERE id = '#{id}'")
          deleted << id
        end
      when 7
        id = deleted.sample(random: rng)
        insert_parent(node, name: 'restored', id: id) if id && !existing.include?(id)
      when 8
        id = existing.sample(random: rng)
        node.exec("INSERT INTO app.children (parent_id, name) VALUES ('#{id}', 'c#{rng.rand(100)}')") if id
      else
        child = node.rows('SELECT id FROM app.children').flatten.sample(random: rng)
        if child && rng.rand(3).zero?
          node.exec("DELETE FROM app.children WHERE id = '#{child}'")
        elsif child
          node.exec("UPDATE app.children SET name = 'r#{rng.rand(100)}' WHERE id = '#{child}'")
        end
      end
      if rng.rand(4).zero?
        from, to = @nodes.sample(2, random: rng)
        H.deliver(from, to)
      end
    end
    H.sync(@nodes)
    assert_converged(@a, @b)
    assert_converged(@a, @c)
  end

  # Only the rows that differ, by id, when two nodes don't match.
  def assert_converged(x, y)
    sx = H.snapshot(x)
    sy = H.snapshot(y)
    diffs = sx.keys.flat_map do |table|
      ix = sx[table].to_h { |row| [ row[0], row ] }
      iy = sy[table].to_h { |row| [ row[0], row ] }
      (ix.keys | iy.keys).reject { |id| ix[id] == iy[id] }.map { |id| "#{table} #{id}\n  #{x.name}: #{ix[id].inspect}\n  #{y.name}: #{iy[id].inspect}" }
    end
    assert diffs.empty?, "#{x.name} and #{y.name} differ:\n#{diffs.join("\n")}"
  end

  # Found by the soak test: two peers' batches applied side by side. b's delete
  # of a row found nothing (c's insert of it not yet committed), c's insert
  # found no tombstone (b's delete not yet committed): the row and its
  # tombstone both, for good. Batches are now applied one at a time.
  test "a delete and the row's insert applied at once from two peers: the row goes" do
    id = @c.value("INSERT INTO app.parents (name) VALUES ('raced') RETURNING id")
    H.deliver(@c, @b)
    @b.exec("DELETE FROM app.parents WHERE id = '#{id}'")
    held = VueScaffold::Replication::Sql.connect(@a.conninfo)
    held.execute('BEGIN')
    VueScaffold::Replication::Sender.new(@c.sql, held, peer_origin: @a.origin).tap(&:hello!).deliver! # c's insert, not committed
    racer = Thread.new { H.deliver(@b, @a) }                                                       # b's delete, meanwhile
    sleep 1
    held.execute('COMMIT')
    racer.join
    H.sync(@nodes)
    @nodes.each { |n| assert_nil n.value("SELECT id FROM app.parents WHERE id = '#{id}'"), "#{n.name} still has it" }
  ensure
    held&.close
  end

  # Found in production: every node inserts a cron slot's job, the same id and
  # version. A peer's copy arriving while this node's own insert of it was not
  # yet committed found no row, inserted it, and failed on the primary key
  # once that commit came: the whole delivery refused, sent again a second
  # later (a few times an hour on every node). The change is now applied
  # again, to the row it met.
  test "a row's insert arriving while this node's own insert of it is uncommitted: merged into it, the delivery not refused" do
    id = SecureRandom.uuid
    version = ((Time.utc(2027, 1, 1, 17, 25).to_i * 1000) - VueScaffold::Replication::Schema::EPOCH_MS) << 20
    insert = "SET LOCAL vs.version = '#{version}'; INSERT INTO admin.vs_jobs (id, job_class, data, kind) " \
             "VALUES ('#{id}', 'SlotJob', '{\"job_id\": \"#{id}\"}', 'any') ON CONFLICT (id) DO NOTHING"
    @b.exec("BEGIN; #{insert}; COMMIT")
    held = VueScaffold::Replication::Sql.connect(@a.conninfo)
    held.execute('BEGIN')
    held.execute(insert)                             # a's own, not yet committed
    racer = Thread.new { H.deliver(@b, @a) }         # b's copy, meanwhile: it waits on a's
    sleep 1
    held.execute('COMMIT')
    assert_equal 1, racer.value
    H.sync(@nodes)
    rows = @nodes.map { |node| node.rows("SELECT id, job_class, data::text, state, __vs_sync__::text FROM admin.vs_jobs WHERE id = '#{id}'") }
    assert_equal 1, rows.first.size
    assert_equal [ rows.first ] * 3, rows
  ensure
    held&.close
  end

  # Found by the soak test: a sender waiting on a peer that never answered was
  # silent for good. Every peer call is now bounded, at the peer and here.
  test 'a delivery stuck at the peer ends in an error: its statement timeout, or this side giving up' do
    @a.exec("INSERT INTO app.parents (name) VALUES ('waits')")
    blocker = VueScaffold::Replication::Sql.connect(@b.conninfo)
    blocker.execute('BEGIN')
    blocker.execute("SELECT pg_advisory_xact_lock(#{VueScaffold::Replication::Schema::APPLY_LOCK})") # (an apply that never ends)
    [ [ { statement_timeout: 1, deadline: 30 }, PG::QueryCanceled ], [ { statement_timeout: 60, deadline: 2 }, VueScaffold::Replication::Sql::Timeout ] ].each do |limits, error|
      peer = VueScaffold::Replication::Sql.peer(@b.conninfo, nil, **limits)
      sender = VueScaffold::Replication::Sender.new(@a.sql, peer, peer_origin: @b.origin)
      sender.hello!
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(error) { sender.deliver! }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
      peer.pg.finish unless peer.pg.finished?
    end
    blocker.execute('ROLLBACK')
    H.deliver(@a, @b)
    assert_equal 'waits', @b.value("SELECT name FROM app.parents WHERE name = 'waits'")
  ensure
    blocker&.close
  end
end
