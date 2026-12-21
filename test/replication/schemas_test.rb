require 'test_helper'
require_relative 'harness'

# Foreign keys across schemas (§9.5): a table's name read from the catalogs
# as schema.table, whatever the search path. The apply functions run with
# search_path = admin, pg_catalog, where regclass::text leaves admin's tables
# unqualified ("owners", not "admin.owners"): a child of an admin table was
# held for good, its parent taken for one still on its way (found by a host
# app: every access rule, pointing at admin.users, held on the other nodes),
# and a delete arriving for a parent didn't remove its admin children first.
class ReplicationSchemasTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness

  setup do
    @a, @b = @nodes = H.build(2)
    @nodes.each do |node|
      node.exec(<<~SQL)
        CREATE TABLE admin.owners (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text);
        CREATE TABLE app.pets (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text,
                               owner_id uuid REFERENCES admin.owners (id) ON DELETE CASCADE);
        CREATE INDEX ON app.pets (owner_id);
        CREATE TABLE admin.collars (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), pet_id uuid REFERENCES app.pets (id));
        CREATE INDEX ON admin.collars (pet_id);
      SQL
      VueScaffold::Replication.attach_all!(node.sql, schemas: %w[app admin], local_columns: { 'app.parents' => %w[child_count] })
    end
  end

  teardown { H.teardown(@nodes) }

  test 'a row whose parent is in admin applies once the parent is there' do
    owner = @a.value("INSERT INTO admin.owners (name) VALUES ('Ada') RETURNING id")
    pet = @a.value("INSERT INTO app.pets (name, owner_id) VALUES ('Rex', '#{owner}') RETURNING id")
    H.sync(@nodes)
    assert_equal 'Rex', @b.value("SELECT name FROM app.pets WHERE id = '#{pet}'")
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_held')
    # and one written later, its parent long there
    later = @a.value("INSERT INTO app.pets (name, owner_id) VALUES ('Fido', '#{owner}') RETURNING id")
    H.sync(@nodes)
    assert_equal 'Fido', @b.value("SELECT name FROM app.pets WHERE id = '#{later}'")
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_held')
  end

  test "a parent's delete arriving removes its children in admin first (NO ACTION)" do
    owner = @a.value("INSERT INTO admin.owners (name) VALUES ('Ada') RETURNING id")
    pet = @a.value("INSERT INTO app.pets (name, owner_id) VALUES ('Rex', '#{owner}') RETURNING id")
    H.sync(@nodes)
    @b.exec("INSERT INTO admin.collars (pet_id) VALUES ('#{pet}')") # (b's, not yet sent)
    @a.exec("DELETE FROM app.pets WHERE id = '#{pet}'")
    H.deliver(@a, @b)
    assert_equal '0', @b.value("SELECT count(*) FROM app.pets WHERE id = '#{pet}'")
    assert_equal '0', @b.value('SELECT count(*) FROM admin.collars')
    H.sync(@nodes)
    assert_equal [ '0', '0' ], @nodes.map { |n| n.value('SELECT count(*) FROM admin.collars') }
  end

  test 'the names read alike whatever the search path' do
    @a.exec('SET search_path = admin, pg_catalog')
    assert_equal [ [ 'app.pets', '{owner_id}', 'admin.owners' ], [ 'admin.collars', '{pet_id}', 'app.pets' ] ].sort,
                 @a.rows(<<~SQL).sort
                   SELECT admin.vs_table_name(c.conrelid), array_agg(a.attname)::text, admin.vs_table_name(c.confrelid)
                   FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
                   WHERE c.contype = 'f' AND c.conrelid IN ('app.pets'::regclass, 'admin.collars'::regclass) GROUP BY 1, 3
                 SQL
    assert_equal [ 'app.pets', 'owner_id', 'admin.owners', 'c' ], VueScaffold::Replication::Attach.parents(@a.sql, 'app.pets').first.values_at(0, 2, 3).unshift('app.pets')
  ensure
    @a.exec('RESET search_path')
  end
end
