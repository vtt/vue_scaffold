require 'test_helper'

# `scaffold :private`: the model's own authorization. Runs the README's Ticket
# example as written (read from the README), so the documented code works.
class PrivateModelTest < ScaffoldTestCase
  README = File.read(File.expand_path('../../docs/authorization.md', __dir__)) # (the documentation's page)
  TICKET = README[/^# Tickets belong to the user who opened them.*?^end\n/m] or raise 'Ticket example not found in the README'

  setup do
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.tickets (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, owner_id uuid, subject varchar NOT NULL,
        created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL)
    SQL
    Object.class_eval(TICKET.sub('class Ticket < ApplicationRecord', "class Ticket < ApplicationRecord\n  self.table_name = 'public.tickets'")) unless Object.const_defined?(:Ticket)
    Ticket.instance_variable_set(:@vs_scaffolded, true)
    Ticket.reset_column_information
    VueScaffold::Auditable.ensure_column(Ticket)
    VueScaffold::Paths.reset!
    VueScaffold::Model.clear_configs
    @alice = person('alice')
    @bob = person('bob')
  end

  teardown do
    Ticket.instance_variable_set(:@vs_scaffolded, false)
    VueScaffold::Paths.reset!
    ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!('public.tickets')
  end

  def person(login) = VueScaffold::User.create!(login: login, name: login.capitalize, email: "#{login}@example.org", password: GemData::PASSWORD, enabled: true)
  def as(user) = (reset!; sign_in(user))
  def items(result) = result.body.dig('_scaffold_', 'items')
  def path = '/en/tickets'

  test 'the example is a private model with its own rules, without the gem permissions' do
    assert Ticket.vs_features.include?(:private)
    assert_not Ticket.include?(VueScaffold::Authorizable)
    assert_not Ticket.vs_unruled?
  end

  test 'owners create, see, edit and delete their own tickets; others see none of them' do
    as(@alice)
    assert_equal 201, scaffold(:post, path, { subject: 'printer jammed' }).status
    ticket = Ticket.find_by!(subject: 'printer jammed')
    assert_equal @alice.id, ticket.owner_id # set from the signed-in user
    assert_equal [ ticket.id ], items(scaffold(:get, path)).map { |row| row['id'] }
    assert_equal 200, scaffold(:put, "#{path}/#{ticket.id}", { subject: 'printer fixed' }).status

    as(@bob)
    assert_empty items(scaffold(:get, path))
    assert_equal 403, scaffold(:get, "#{path}/#{ticket.id}").status
    assert_equal 403, scaffold(:put, "#{path}/#{ticket.id}", { subject: 'hijacked' }).status
    assert_equal 403, scaffold(:delete, "#{path}/#{ticket.id}").status
    assert_equal 'printer fixed', ticket.reload.subject

    as(data.admin) # site admins: everything
    assert_equal [ ticket.id ], items(scaffold(:get, path)).map { |row| row['id'] }
    as(@alice)
    assert_equal 200, scaffold(:delete, "#{path}/#{ticket.id}").status
  end

  test 'visitors get nothing' do
    session = ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: {})
    result = VueScaffold::Cable::Dispatcher.new(session_record: session, ip: '192.0.2.7', base_url: 'http://www.example.com', client: 'visitor')
                                         .call(path: path, verb: 'GET', params: {})
    assert_equal 401, result.status
  end

  test "its audit trail and comments follow the model's rules" do
    ticket = Ticket.create!(subject: 'vpn down', owner: @alice)
    nesting = ->(association) { { _nesting_: { parent: 'Ticket', parent_id: ticket.id, association: association } } }
    as(@alice)
    assert_operator items(scaffold(:get, '/en/audits', nesting.('audits'))).size, :>=, 1
    assert_equal 201, scaffold(:post, '/en/comments', nesting.('notes').merge(text: 'still down', commentable_id: ticket.id, commentable_type: 'Ticket')).status
    as(@bob)
    assert_equal 0, VueScaffold::Audit.authorized_query(@bob).where(item_type: 'Ticket').count
    assert_equal 0, VueScaffold::Comment.authorized_query(@bob).where(commentable_type: 'Ticket').count
    assert_equal 403, scaffold(:post, '/en/comments', nesting.('notes').merge(text: 'me too', commentable_id: ticket.id, commentable_type: 'Ticket')).status
  end

  test 'its recycle bin shows owners their own deleted tickets' do
    ticket = Ticket.create!(subject: 'lost badge', owner: @alice)
    as(@alice)
    scaffold(:delete, "#{path}/#{ticket.id}")
    audit_ids = items(scaffold(:get, "#{path}/recycle_list")).map { |row| row['id'] }
    assert_equal 1, audit_ids.size
    as(@bob)
    assert_empty items(scaffold(:get, "#{path}/recycle_list"))
    as(@alice)
    assert_equal 200, scaffold(:post, "#{path}/#{audit_ids.first}/recycle_recover").status
    assert Ticket.exists?(ticket.id)
  end

  test 'without recycle_scope, a private model keeps its deleted records for admins' do
    bare = Class.new(ApplicationRecord) do
      self.table_name = 'public.tickets'
      def self.name = 'BareTicket'
      scaffold :private
      def self.authorized_query(user, permission = 'read', options = {}) = user.is_a?(VueScaffold::User) ? unscoped : none
    end
    audits = VueScaffold::Audit.unscoped.where(item_type: 'BareTicket')
    assert_equal audits.none.to_sql, bare.recycle_scope(@alice, audits).to_sql
    assert_equal audits.to_sql, bare.recycle_scope(data.admin, audits).to_sql
  ensure
    bare&.instance_variable_set(:@vs_scaffolded, false)
  end
end
