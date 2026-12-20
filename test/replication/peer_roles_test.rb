require 'test_helper'
require_relative 'harness'

# config.replication_role: the role peers log in as, 'vs_peer' by default. A
# role is the PostgreSQL server's, shared by every database there, so apps
# sharing a server each set their own: two databases here stand for two
# apps on one server, each set up with its role (its password; its own
# database's peer functions granted to it alone).
class PeerRolesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  R = VueScaffold::Replication
  ROLES = { a: 'vs_peer_roles_test_a', b: 'vs_peer_roles_test_b' }.freeze

  def with_role(name)
    saved = VueScaffold.config.replication_role
    VueScaffold.config.replication_role = name
    yield
  ensure
    VueScaffold.config.replication_role = saved
  end

  def password_of(role) = H.admin.select_value("SELECT rolpassword FROM pg_authid WHERE rolname = #{H.admin.quote(role)}")

  # a superuser's connection to the node's database, taking the role (its
  # grants, not its password, are what is checked)
  def as(role, node) = R::Sql.connect(node.conninfo).tap { |conn| conn.execute("SET ROLE #{role}") }

  setup do
    @a, @b = H.build(2)
    with_role(ROLES[:a]) do
      R::Schema.create_role!(H.admin, password: 'app-a-peer-password-0123456789abcdef')
      R::Schema.install!(@a.sql)
    end
    @a_password = password_of(ROLES[:a])
    with_role(ROLES[:b]) do
      R::Schema.create_role!(H.admin, password: 'app-b-peer-password-0123456789abcdef')
      R::Schema.install!(@b.sql)
    end
  end

  teardown do
    @connections&.each(&:close)
    H.teardown([ @a, @b ].compact) # (their databases first: the grants go with them)
    ROLES.each_value { |role| H.admin.execute("DROP ROLE IF EXISTS #{role}") }
  end

  test "each app's role calls its own database's peer functions, and is refused in the other's" do
    @connections = [ as(ROLES[:a], @a), as(ROLES[:a], @b), as(ROLES[:b], @b), as(ROLES[:b], @a) ]
    own_a, a_in_b, own_b, b_in_a = @connections
    assert_operator own_a.select_rows('SELECT * FROM admin.vs_table_settings()').size, :>, 0
    assert_operator own_b.select_rows('SELECT * FROM admin.vs_table_settings()').size, :>, 0
    assert_raises(PG::InsufficientPrivilege) { a_in_b.select_rows('SELECT * FROM admin.vs_table_settings()') }
    assert_raises(PG::InsufficientPrivilege) { b_in_a.select_rows('SELECT * FROM admin.vs_table_settings()') }
    assert_raises(PG::InsufficientPrivilege) { own_a.select_value('SELECT count(*) FROM admin.vs_state') } # (no table, as ever)
  end

  test "setting up the second app's role leaves the first one's password alone" do
    assert @a_password.present?
    assert_equal @a_password, password_of(ROLES[:a])
    assert_not_equal password_of(ROLES[:a]), password_of(ROLES[:b])
  end

  test 'peers log in as the configured role; vs_peer by default; a plain identifier only' do
    settings = R::Settings.allocate.tap { |s| s.instance_variable_set(:@password, 'pw') }
    assert_equal 'vs_peer', VueScaffold::Config.new.replication_role
    assert_equal "user=#{VueScaffold.config.replication_role} password=pw", settings.peer_credentials
    with_role(ROLES[:b]) { assert_equal "user=#{ROLES[:b]} password=pw", settings.peer_credentials }
    [ 'Vs_Peer', 'vs-peer', 'vs_peer; DROP ROLE x', '', '1abc', 'a' * 64 ].each do |bad|
      assert_raises(ArgumentError, bad) { VueScaffold.config.replication_role = bad }
    end
    assert_equal 'vs_peer', VueScaffold.config.replication_role
  end
end
