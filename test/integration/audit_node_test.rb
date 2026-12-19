require 'test_helper'

# The Audits list's Node column: the node an entry was written on, from its
# version's origin (replication, §6.4: a version's low 10 bits). Shown only
# with another active node; alone (or without replication), not at all.
class AuditNodeTest < ScaffoldTestCase
  class Host
    include VueScaffold::Audit::ScaffoldColumns
  end

  test 'without replication, or alone: no Node column, listed or searched' do
    sign_in(data.admin)
    VueScaffold::Audit.instance_variable_set(:@node_column_at, nil)
    assert_not VueScaffold::Audit.node_column?
    assert_not VueScaffold::Audit.authorized_column_for?(data.admin, 'read', 'node')
    assert VueScaffold::Audit.authorized_column_for?(data.admin, 'read', 'location')
    columns = scaffold(:get, '/en/audits').body['_scaffold_']['config']['list']['columns']
    assert_includes columns, 'location'
    assert_not_includes columns, 'node'
  end

  test "an entry's node: its version's origin, by name; none without a version" do
    host = Host.new
    host.instance_variable_set(:@audit_node_names, { 2 => 'hel1', 3 => 'hel2' })
    entry = ->(version) { Struct.new(:version) { def has_attribute?(name) = name == '__vs_sync__' && !version.nil?; def [](_) = version }.new(version) }
    stamp = ((90_000_000_000 << 20) | (5 << 10) | 3)                                             # (a time, a counter, origin 3)
    assert_equal 'hel2', host.audit_node_column(entry.({ '_' => stamp }), {})[:value]
    assert_equal 'hel1', host.audit_node_column(entry.(%({"_": #{(stamp >> 10 << 10) | 2}})), {})[:value] # (as text, as a raw read gives it)
    assert_equal '', host.audit_node_column(entry.(nil), {})[:value]                              # (written before replication)
    assert_equal '', host.audit_node_column(entry.({ '_' => (stamp >> 10 << 10) | 9 }), {})[:value] # (an origin no node has)
  end

  test 'searched and sorted by the node named by its origin' do
    assert_match(/n\.origin = \(\(audits\.__vs_sync__->>'_'\)::bigint & 1023\)/, VueScaffold::Audit.audit_node_sql)
    config = VueScaffold::Audit.vs_config[:columns][:node]
    assert_equal [ VueScaffold::Audit.audit_node_sql ] * 2, config.values_at(:search_sql, :sort_sql)
    assert_equal %i[created_at location node operator], VueScaffold::Audit.vs_config[:list][:columns].first(4) # (between Location and Operator)
  end
end
