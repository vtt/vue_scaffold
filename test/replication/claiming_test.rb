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

  test 'the row read for the keys: only what the unique indexes read; arrays and bytea as the database writes them' do
    conn = ActiveRecord::Base.connection
    conn.execute("ALTER TABLE projects ADD COLUMN labels varchar[] NOT NULL DEFAULT '{}'")
    conn.execute("ALTER TABLE projects ADD COLUMN words varchar[] GENERATED ALWAYS AS (string_to_array(name, ' ')) STORED")
    conn.execute('ALTER TABLE projects ADD COLUMN blob bytea')
    conn.execute('ALTER TABLE projects ADD COLUMN stamp bytea')
    conn.execute("CREATE UNIQUE INDEX projects_labels ON projects (labels, stamp) WHERE labels <> '{}'")
    R::Attach.attach!(conn, 'public.projects') # (its unique indexes read again)
    R::Claiming.reset!
    Project.reset_column_information
    binary = "\xFF\x00\xFEnot utf-8".b
    project = Project.create!(name: 'Apollo Y', labels: [ 'a', 'b "c"', 'd,e' ], blob: binary, stamp: "\x01\xFF".b)
    assert_equal [ [ 'a', 'b "c"', 'd,e' ], binary ], [ project.reload.labels, project.blob ]
    assert_equal %w[Apollo Y], project.words
    project.update!(name: 'Apollo Z', labels: [], blob: "\xFE".b)
    assert_equal 'Apollo Z', project.reload.name
    row = R::Claiming.row(project) { |attr| project[attr] }
    assert_equal %w[id labels name stamp], row.keys.sort, 'the content (blob) and what no index reads left out'
    assert_equal [ '{}', '\\x01ff' ], row.values_at('labels', 'stamp')
    taken = Project.new(name: 'Apollo W', labels: [ 'a', 'b "c"', 'd,e' ], stamp: "\x01\xFF".b)
    assert taken.save, 'its first holder let it go (labels emptied): claimed now by this one'
    clash = Project.new(name: 'Apollo V', labels: [ 'a', 'b "c"', 'd,e' ], stamp: "\x01\xFF".b)
    assert_not clash.save, 'the key computed from the array and the bytea: the same, so taken'
    assert_equal [ :taken ], clash.errors.details[:labels].map { |d| d[:error] }
  ensure
    Project.reset_column_information
    R::Claiming.reset!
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
