require 'test_helper'
require_relative 'harness'

# Values reach the peers exactly as written: a numeric's scale and every
# digit, a jsonb number as it was stored. Found in production: the sender
# decoded each change's values into Ruby objects and encoded them again, so
# every number with a decimal point passed through a Float (jsonb's -0.100000
# arrived as -0.1, the consistency check's hashes differed; a numeric would
# have lost digits past ~15 and its scale).
class ReplicationValuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication

  # (scale kept, digits past a Float's, jsonb's own numbers, a float8 at its limits)
  AMOUNTS = [ '1.10', '12345678901234567890.123456789012345678', '-0.000000000000000000001', '100' ].freeze
  TAGS = '{"score": -0.100000, "metric_score": 0.100000, "big": 98765432109876543210.0123456789, "n": 7, "s": "1.50", "list": [1.0, 2.50]}'.freeze
  RATIOS = [ '0.1', '1e-300', '1.7976931348623157e+308' ].freeze

  setup do
    @a, @b, @c = @nodes = H.build(3)
    @nodes.each do |node|
      node.exec("SET vs.capture = 'off'; ALTER TABLE app.parents ADD COLUMN amount numeric, ADD COLUMN ratio double precision; RESET vs.capture")
      R.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] })
    end
  end

  teardown { H.teardown(@nodes) }

  def texts(node, ids)
    node.rows("SELECT amount::text, ratio::text, tags::text FROM app.parents WHERE id IN (#{ids.map { |id| "'#{id}'" }.join(', ')}) ORDER BY name")
  end

  def insert(node, i)
    node.value("INSERT INTO app.parents (name, amount, ratio, tags) VALUES ('v#{i}', '#{AMOUNTS[i % AMOUNTS.size]}', '#{RATIOS[i % RATIOS.size]}', " \
               "'#{TAGS}') RETURNING id")
  end

  def assert_same_everywhere(ids)
    expected = texts(@a, ids)
    assert_equal AMOUNTS, expected.first(AMOUNTS.size).map(&:first), 'as written, on the writer'
    @nodes.drop(1).each { |node| assert_equal expected, texts(node, ids), node.name }
    @nodes.combination(2).each do |from, to|
      id = R::Consistency.check!(from.sql, peers: [ [ to.origin, to.name, to.conninfo ] ], connect: ->(info) { R::Sql.connect(info) }, settle: -> { true }).first
      assert_equal [ 'ok', '0' ], from.sql.select_rows("SELECT state, mismatches FROM admin.vs_checks WHERE id = '#{id}'").first, "#{from.name}-#{to.name}"
    end
  end

  test 'inserts and updates: every numeric, float and jsonb number as written' do
    ids = AMOUNTS.size.times.map { |i| insert(@a, i) }
    H.sync(@nodes)
    assert_same_everywhere(ids)

    @b.exec("UPDATE app.parents SET amount = '0.50', tags = '{\"score\": 2.000}' WHERE id = '#{ids.first}'") # (an update from another node, one column each)
    H.sync(@nodes)
    assert_equal [ '0.50', '{"score": 2.000}' ], @c.rows("SELECT amount::text, tags::text FROM app.parents WHERE id = '#{ids.first}'").first
    assert_equal texts(@b, ids), texts(@a, ids)
  end

  test 'a large transaction, delivered in parts: the same' do
    ids = @a.sql.transaction { AMOUNTS.size.times.map { |i| insert(@a, i) } }
    @nodes.drop(1).each { |to| H.deliver(@a, to, large: 2, part: 1) }
    assert_same_everywhere(ids)
  end
end
