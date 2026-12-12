require 'test_helper'

# Rails saves claim their unique values first (§10), in the dummy app: this
# database a node, with a second node that can't be reached (so claims are
# needed, and it counts as down).
class ReplicationClaimingTest < ActiveSupport::TestCase
  R = VueScaffold::Replication

  setup do
    conn = ActiveRecord::Base.connection
    R.install!(conn)
    R::Attach.add_column!(conn, 'public.projects')
    R::Attach.attach!(conn, 'public.projects')
    conn.execute(<<~SQL)
      INSERT INTO #{VueScaffold::SCHEMA}.vs_state (epoch, node, origin) VALUES (gen_random_uuid(), 'here', 1);
      INSERT INTO #{VueScaffold::SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (1, 'here', NULL), (2, 'away', 'host=127.0.0.1 port=1 dbname=x');
    SQL
    R.instance_variable_set(:@settings, R::Settings.new('node' => 'here', 'address' => '127.0.0.1', 'password' => 'x'))
    Project.include(R::Claiming) unless Project.include?(R::Claiming)
    R::Claiming.reset!
    R::Claiming.limit = 0.3
  end

  teardown do
    R.remove_instance_variable(:@settings)
    R::Claiming.reset!
    R::Claiming.limit = R::Claims::LIMIT
  end

  test 'a save claims its unique value first, then passes the database\'s check' do
    project = Project.create!(name: 'Apollo X')
    assert project.persisted?
    assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_claims").to_i, 'the row holds it now'
  end

  test 'without the claim the database refuses the value' do
    error = assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.connection.execute("INSERT INTO projects (id, name, created_at, updated_at) VALUES (gen_random_uuid(), 'raw', now(), now())")
    end
    assert_match(/not claimed across the cluster/, error.message)
  end

  test 'a value another record is claiming at the moment: an error to try again, nothing written' do
    ActiveRecord::Base.connection.execute(<<~SQL)
      INSERT INTO #{VueScaffold::SCHEMA}.vs_claims (idx, key, record_id, tbl, node) VALUES ('public.index_projects_on_name', '["Held"]', gen_random_uuid(), 'public.projects', 2)
    SQL
    project = Project.new(name: 'Held')
    assert_not project.save
    assert_match(/other sites/, project.errors[:base].first)
    assert_not Project.exists?(name: 'Held')
  end
end
