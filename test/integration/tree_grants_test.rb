require 'test_helper'

# A tree model (its parent its own model): a node granted for its
# descendants reaches its whole subtree, nodes and the records under them,
# at any depth; its siblings stay out; a new node under a reached one may be
# made there.
class TreeGrantsTest < ScaffoldTestCase
  setup do
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.tree_nodes (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, parent_id uuid REFERENCES public.tree_nodes(id),
        name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.tree_leaves (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, tree_node_id uuid REFERENCES public.tree_nodes(id),
        name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
    SQL
    unless Object.const_defined?(:TreeNode)
      Object.const_set(:TreeNode, Class.new(ApplicationRecord) do
        self.table_name = 'public.tree_nodes'
        include VueScaffold::Authorizable
        belongs_to :parent, class_name: 'TreeNode', optional: true
      end)
      Object.const_set(:TreeLeaf, Class.new(ApplicationRecord) do
        self.table_name = 'public.tree_leaves'
        include VueScaffold::Authorizable
        belongs_to :tree_node
      end)
    end
    [ TreeNode, TreeLeaf ].each(&:reset_column_information)
    @top = TreeNode.create!(name: 'ca')
    @mid = TreeNode.create!(name: 'on.ca', parent: @top)
    @deep = TreeNode.create!(name: 'tor.on.ca', parent: @mid)
    @sibling = TreeNode.create!(name: 'us')
    @leaf = TreeLeaf.create!(tree_node: @deep, name: 'www')
    @outside = TreeLeaf.create!(tree_node: @sibling, name: 'www')
  end

  teardown do
    %w[public.tree_leaves public.tree_nodes].each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) }
  end

  def grant(name, node, descendants: true)
    VueScaffold::Permission.create!(group: data[:group], name: name, item_type: 'TreeNode', item_id: node.id, permissible_self: true, permissible_descendants: descendants)
    bump(data.member)
  end

  test 'a node granted for its descendants reaches its subtree at any depth, and the records under it; its sibling stays out' do
    grant('read', @mid)
    member = data.member.reload
    assert_equal [ @mid, @deep ].map(&:id).sort, TreeNode.authorized_query(member, 'read').pluck(:id).sort
    assert @deep.authorized_for?(member, 'read')
    assert_not @top.authorized_for?(member, 'read')
    assert_equal [ @leaf.id ], TreeLeaf.authorized_query(member, 'read').pluck(:id)
    assert_not @outside.authorized_for?(member, 'read')
  end

  test 'for itself only: no subtree' do
    grant('read', @mid, descendants: false)
    assert_equal [ @mid.id ], TreeNode.authorized_query(data.member.reload, 'read').pluck(:id)
  end

  test 'a new node under a reached one may be made there; not under the sibling' do
    grant('create', @top)
    member = data.member.reload
    assert TreeNode.new(name: 'qc.ca', parent: @deep).placement_authorized_for?(member, 'create')
    assert_not TreeNode.new(name: 'ny.us', parent: @sibling).placement_authorized_for?(member, 'create')
  end
end
