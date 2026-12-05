require 'test_helper'

# The platform's models (users, groups, memberships, grants) pass nothing
# down: an app's record pointing at a user or a group gets no access from it.
# What an app wants from such a link it declares itself; the two rules here
# are docs/authorization.md's examples, read from it.
class PlatformParentsTest < ScaffoldTestCase
  TABLES = %w[public.pp_tickets public.pp_documents].freeze

  setup do
    uuid = VueScaffold::AuditPartitions.uuidv7_sql
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.pp_tickets (id uuid PRIMARY KEY DEFAULT #{uuid}, assignee_id uuid, subject varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.pp_documents (id uuid PRIMARY KEY DEFAULT #{uuid}, group_id uuid, title varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
    SQL
    define_models
    models.each { |model| model.instance_variable_set(:@vs_scaffolded, true); model.reset_column_information; VueScaffold::Auditable.ensure_column(model) }
    VueScaffold::Paths.reset!
    @member = data.member                                                        # in data[:group]
    @other = user('other')
    @mine = PpTicket.create!(subject: 'mine', assignee: @member)
    @theirs = PpTicket.create!(subject: 'theirs', assignee: @other)
  end

  teardown do
    models.each { |model| model.instance_variable_set(:@vs_scaffolded, false) } # (registered for this test only: the tables go with it)
    VueScaffold::Paths.reset!
    TABLES.each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) }
  end

  def models = [ PpTicket, PpDocument, PpPlainTicket ]

  # the docs' examples, as written there (class name and table aside)
  def self.documented(name)
    docs = File.read(File.expand_path('../../docs/authorization.md', __dir__))
    docs[/^```ruby\n(class #{name} < ApplicationRecord\n.*?^end\n)```/m, 1] or raise "docs/authorization.md: no #{name} example"
  end

  def define_models
    return if Object.const_defined?(:PpTicket)
    { 'Ticket' => [ 'PpTicket', 'public.pp_tickets' ], 'Document' => [ 'PpDocument', 'public.pp_documents' ] }.each do |name, (model, table)|
      code = self.class.documented(name).sub("class #{name} < ApplicationRecord\n", "class #{model} < ApplicationRecord\n  self.table_name = '#{table}'\n")
      Object.class_eval(code, __FILE__, __LINE__)
    end
    # the same table, declaring nothing
    Object.const_set(:PpPlainTicket, Class.new(ApplicationRecord) do
      self.table_name = 'public.pp_tickets'
      def self.name = 'PpPlainTicket'
      scaffold :auditing
      belongs_to :assignee, class_name: 'VueScaffold::User', optional: true
    end)
  end

  def manager!
    group = VueScaffold::Group.create!(name: 'Managed', enabled: true)          # an empty group
    VueScaffold::Membership.create!(user: @member, group: group, role: VueScaffold::Membership::MANAGER, enabled: true)
    @member.reload
  end

  test 'a record pointing at a user gets nothing from it: not its user, not a manager, not a group mate' do
    plain_mine = PpPlainTicket.find(@mine.id)
    assert_not plain_mine.authorized_for?(@member)                               # (assigned to them: nothing declared)
    assert_not plain_mine.authorized_for?(@member, 'update')
    VueScaffold::Membership.create!(user: @other, group: data[:group], enabled: true) # a group mate's
    assert_not PpPlainTicket.find(@theirs.id).authorized_for?(@member.reload)
    manager!
    assert_empty PpPlainTicket.authorized_query(@member).to_a                    # a manager of any group: nothing either
    assert_not PpPlainTicket.new(subject: 'new', assignee: @other).authorized_for?(@member, 'create')
    assert_not PpPlainTicket.authorized_for?(@member)                            # (no list, no New)
  end

  test "a deleted record pointing at a user isn't in that user's recycle bin" do
    VueScaffold::Audit.set(ip_address: nil, user_id: nil, user_login: nil) { PpPlainTicket.find(@mine.id).destroy! }
    audits = VueScaffold::Audit.unscoped.where(item_type: 'PpPlainTicket', event: 'deleted')
    assert_empty PpPlainTicket.recycle_scope(@member, audits).to_a
  end

  test 'grants still reach it, as on any model' do
    data[:group].permissions.create!(name: 'read', item_type: 'PpPlainTicket', permissible_self: true, enabled: true)
    bump(@member)
    assert_equal 2, PpPlainTicket.authorized_query(@member.reload).count
  end

  test 'the documented "assigned to me": read and update their own, nothing else, and no reassigning' do
    assert @mine.authorized_for?(@member, 'read')
    assert @mine.authorized_for?(@member, 'update')
    assert_not @mine.authorized_for?(@member, 'delete')
    assert_not @theirs.authorized_for?(@member, 'read')
    assert_equal [ @mine.id ], PpTicket.authorized_query(@member).pluck(:id)
    assert PpTicket.authorized_for?(@member)                                     # (their list)
    @mine.assignee = @other
    assert_not @mine.authorized_for?(@member, 'update')                          # moving it to someone else: creating it there
    manager!
    assert_equal [ @mine.id ], PpTicket.authorized_query(@member).pluck(:id)     # managing a group adds nothing
  end

  test 'the documented "members of its group": they read its documents, nobody else, and only read' do
    ours = PpDocument.create!(title: 'ours', group: data[:group])
    other = PpDocument.create!(title: 'other', group: VueScaffold::Group.create!(name: 'Elsewhere', enabled: true))
    assert ours.authorized_for?(@member, 'read')
    assert_not ours.authorized_for?(@member, 'update')
    assert_not other.authorized_for?(@member, 'read')
    assert_not ours.authorized_for?(@other, 'read')
    data[:membership].update!(enabled: false)                                    # a disabled membership: not theirs any more
    assert_not ours.authorized_for?(@member.reload, 'read')
  end

  test 'visitors get nothing through those rules' do
    assert_empty PpTicket.authorized_query(nil).to_a
    assert_empty PpDocument.authorized_query(nil).to_a
  end
end
