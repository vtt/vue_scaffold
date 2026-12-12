require 'test_helper'
require_relative 'harness'

# Column groups (§9.2) and jsonb merged by key (§9.3).
class ReplicationColumnsTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness

  setup { @a, @b, @c = @nodes = H.build(3) }
  teardown { H.teardown(@nodes) }

  def parent(id, node = @a) = node.rows("SELECT prefs::text, tags::text, starts_on, ends_on FROM app.parents WHERE id = '#{id}'").first

  def converged!
    H.sync(@nodes)
    assert_equal H.snapshot(@a), H.snapshot(@b)
    assert_equal H.snapshot(@a), H.snapshot(@c)
  end

  test 'a group (from a CHECK constraint) is won or lost whole: a merge never breaks it' do
    id = @a.value("INSERT INTO app.parents (name, starts_on, ends_on) VALUES ('p', 1, 10) RETURNING id")
    H.sync(@nodes)
    @a.exec("UPDATE app.parents SET starts_on = 6 WHERE id = '#{id}'")       # (6, 10)
    sleep 0.002
    @b.exec("UPDATE app.parents SET ends_on = 5 WHERE id = '#{id}'")         # (1, 5), later
    converged!                                                              # (6, 5) would break the CHECK
    assert_equal %w[1 5], parent(id).last(2)
  end

  test 'jsonb: different keys set on two nodes both stay; a removed key stays removed' do
    id = @a.value(%(INSERT INTO app.parents (name, prefs) VALUES ('p', '{"x": 1, "y": 1}') RETURNING id))
    H.sync(@nodes)
    @a.exec(%(UPDATE app.parents SET prefs = prefs || '{"k1": 1}' WHERE id = '#{id}'))
    @b.exec(%(UPDATE app.parents SET prefs = (prefs - 'x') || '{"k2": 2}' WHERE id = '#{id}'))
    @c.exec(%(UPDATE app.parents SET prefs = prefs || '{"y": 3}' WHERE id = '#{id}'))
    converged!
    assert_equal({ 'k1' => 1, 'k2' => 2, 'y' => 3 }, JSON.parse(parent(id).first))
  end

  test 'jsonb: the same key set on two nodes at once, the later wins; recorded where the earlier was made' do
    id = @a.value(%(INSERT INTO app.parents (name, prefs) VALUES ('p', '{}') RETURNING id))
    H.sync(@nodes)
    @a.exec(%(UPDATE app.parents SET prefs = '{"k": "a"}' WHERE id = '#{id}'))
    sleep 0.002
    @c.exec(%(UPDATE app.parents SET prefs = '{"k": "c"}' WHERE id = '#{id}'))
    converged!
    assert_equal({ 'k' => 'c' }, JSON.parse(parent(id).first))
    lost = JSON.parse(@a.value("SELECT detail FROM admin.vs_conflicts WHERE kind = 'overwritten' ORDER BY cid LIMIT 1"))
    assert_equal 'c', lost.dig('values', 'prefs.k')
  end

  test 'a jsonb column kept whole: the later value wins entirely' do
    [ @a, @b ].each do |node|
      VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] }, jsonb_whole: { 'app.parents' => %w[tags] })
    end
    id = @a.value(%(INSERT INTO app.parents (name, tags) VALUES ('p', '{}') RETURNING id))
    H.sync([ @a, @b ])
    @a.exec(%(UPDATE app.parents SET tags = '{"k1": 1}' WHERE id = '#{id}'))
    sleep 0.002
    @b.exec(%(UPDATE app.parents SET tags = '{"k2": 2}' WHERE id = '#{id}'))
    H.sync([ @a, @b ])
    assert_equal({ 'k2' => 2 }, JSON.parse(parent(id, @a)[1]))
    assert_equal({ 'k2' => 2 }, JSON.parse(parent(id, @b)[1]))
  end
end
