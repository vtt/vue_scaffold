require 'test_helper'
require_relative 'harness'
require 'timeout'

# A large transaction (§7.4) comes in parts, and a peer may take it from
# several senders: its origin, then another node relaying it (§7.5) once the
# origin is out of reach. A sender leaves out a change whose row is gone
# since (the delete that follows says it), so a relaying node's copy of the
# transaction holds fewer changes than its origin's. Counted in each
# sender's own log, a part's position meant other changes on each: the
# relaying node resumed past what the peer lacked, and those rows never
# arrived (found by the soak: 68 rows of a 12,000-row transaction missing on
# one node, every check of convergence passing).
class ReplicationRelayPartsTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  SIZES = { large: 10, part: 10 }.freeze
  class Cut < StandardError; end

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) }

  def names(node) = node.sql.select_values("SELECT name FROM app.parents WHERE name LIKE 'big %' ORDER BY name")

  # delivers from a to b until its first part of a large transaction is in, then the link fails
  def first_part_only(from, to)
    peer = R::Sql.connect(to.conninfo)
    sender = R::Sender.new(from.sql, peer, peer_origin: to.origin, **SIZES)
    calls = 0
    sender.define_singleton_method(:apply) { |batch, blobs| super(batch, blobs).tap { raise Cut if (calls += 1) == 1 } }
    sender.hello!
    assert_raises(Cut) { sender.deliver! }
  ensure
    peer&.close
  end

  test 'a relaying node takes over a large transaction partway: every change arrives, though its copy left some out' do
    # (large values: read from the rows when sent, §6.2, as after a type change)
    @a.exec("INSERT INTO app.parents (name, body) SELECT 'big ' || lpad(g::text, 2, '0'), repeat('x', 5000) FROM generate_series(1, 30) g")
    # two of its first part's rows deleted before c got it: c's copy leaves them out
    @a.exec("DELETE FROM app.parents WHERE name IN ('big 03', 'big 05')")
    H.deliver(@a, @c, **SIZES)
    assert_equal 28, @c.value("SELECT count(*) FROM admin.vs_changes WHERE origin = #{@a.origin} AND xid = (SELECT xid FROM admin.vs_transactions WHERE origin = #{@a.origin} AND size = 30)").to_i
    first_part_only(@a, @b) # (b: its first ten, then a out of reach)
    # (before: never done, b's staging short of the end for good, c's
    # sender trying again and again)
    Timeout.timeout(60) { H.deliver(@c, @b, relay_after: 0, **SIZES) } # (c relays the rest)
    Timeout.timeout(120) { H.sync(@nodes) }
    expected = (1..30).map { |i| format('big %02d', i) } - [ 'big 03', 'big 05' ]
    @nodes.each { |node| assert_equal expected, names(node), node.name }
    assert_equal H.snapshot(@a), H.snapshot(@b)
  end

  test "a relaying node's copy lacking the transaction's last changes: it alone delivers it, to its end" do
    @a.exec("INSERT INTO app.parents (name, body) SELECT 'big ' || lpad(g::text, 2, '0'), repeat('x', 5000) FROM generate_series(1, 30) g")
    @a.exec("DELETE FROM app.parents WHERE name IN ('big 03', 'big 29', 'big 30')")
    H.deliver(@a, @c, **SIZES)
    Timeout.timeout(60) { H.deliver(@c, @b, relay_after: 0, **SIZES) } # (b: from c alone, a out of reach)
    big = @a.value("SELECT seq FROM admin.vs_transactions WHERE origin = #{@a.origin} AND size = 30").to_i
    assert_operator @b.value("SELECT seq FROM admin.vs_positions WHERE origin = #{@a.origin}").to_i, :>=, big
    assert_equal 0, @b.value('SELECT count(*) FROM admin.vs_staging').to_i
    assert_equal names(@a), names(@b)
    assert_equal 27, names(@b).size
  end
end
