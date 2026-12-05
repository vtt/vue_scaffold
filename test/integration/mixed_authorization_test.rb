require 'test_helper'

# A public model next to models with authorization: neither side reaches past
# the other's rules. A public parent's delete or recovery does not take its
# protected children with it, its searches do not reveal them, and a public
# child shows (and attaches to) only the protected parents the user may read.
class MixedAuthorizationTest < ScaffoldTestCase
  setup do
    connection = ActiveRecord::Base.connection
    connection.execute(<<~SQL)
      CREATE TABLE public.open_parents (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.secret_children (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, open_parent_id uuid REFERENCES public.open_parents(id),
        secret varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.open_tags (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, project_id uuid, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
    SQL
    define_models
    [ OpenParent, SecretChild, OpenTag ].each do |model|
      model.instance_variable_set(:@vs_scaffolded, true)
      model.reset_column_information
      VueScaffold::Auditable.ensure_column(model)
    end
    VueScaffold::Paths.reset!
    VueScaffold::Model.clear_configs
    open_to_visitors(OpenParent, OpenTag)
    @parent = OpenParent.create!(name: 'open parent')
    @child = SecretChild.create!(open_parent: @parent, secret: 'TOP-SECRET-123')
  end

  teardown do
    [ OpenParent, SecretChild, OpenTag ].each { |model| model.instance_variable_set(:@vs_scaffolded, false) }
    VueScaffold::Paths.reset!
    %w[public.open_parents public.secret_children public.open_tags].each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) } # the tables went with the test
  end

  def define_models
    return if Object.const_defined?(:OpenParent)
    Object.const_set(:OpenParent, Class.new(ApplicationRecord) do
      self.table_name = 'public.open_parents'
      scaffold :auditing # (opened to visitors: open_to_visitors, the Anonymous group's grants)
      def to_label = name
      def self.vs_config
        { list: { columns: [ :name, :secret_children ] }, show: { columns: [ :name, :secret_children ] },
          columns: { secret_children: { search_sql: 'secret_children.secret' } },
          search: { columns: [ :name ], optional_columns: [ :secret_children ], text: [ :name, :secret_children ] } }
      end
    end)
    Object.const_set(:SecretChild, Class.new(ApplicationRecord) do
      self.table_name = 'public.secret_children'
      scaffold :auditing # authorization by default
      belongs_to :open_parent, optional: true, inverse_of: :secret_children
      def to_label = secret
    end)
    OpenParent.has_many :secret_children, inverse_of: :open_parent, dependent: :destroy
    Object.const_set(:OpenTag, Class.new(ApplicationRecord) do
      self.table_name = 'public.open_tags'
      scaffold # (opened to visitors: open_to_visitors)
      belongs_to :project, optional: true
      def to_label = name
      def self.vs_config = { list: { columns: [ :name, :project ] }, create: { columns: [ :name, :project ] }, show: { columns: [ :name, :project ] } }
    end)
  end

  def visit(verb, request_path, params = {})
    @visitor ||= ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: {})
    params = params.to_h { |k, v| [ k.to_s, k.to_s.match?(/\A_(searching|sorting|pagination|nesting|refresh)_\z/) && !v.is_a?(String) ? v.to_json : v ] }
    result = VueScaffold::Cable::Dispatcher.new(session_record: @visitor, ip: '192.0.2.7', base_url: 'http://www.example.com', client: 'visitor')
                                         .call(path: request_path, verb: verb.to_s.upcase, params: params)
    Result.new(status: result.status, status_text: result.status_text, body: result.json.nil? ? nil : JSON.parse(result.json.to_json))
  end

  def items(result) = result.body.dig('_scaffold_', 'items')
  def search(by, value) = { _searching_: { text: '', columns: { by => { 'operator' => 'contains', 'value1' => value } } } }

  test 'a model uses authorization by default: Authorizable is included for it' do
    assert SecretChild.include?(VueScaffold::Authorizable)
    assert OpenParent.include?(VueScaffold::Authorizable)                    # (opened to visitors by grants: the same rules)
    assert_equal 401, visit(:get, '/en/secret_children').status
    assert_equal 401, visit(:get, "/en/secret_children/#{@child.id}").status
  end

  def private_model(name, &rules)
    model = Class.new(ApplicationRecord) do
      self.table_name = 'public.open_tags'
      define_singleton_method(:name) { name }
      scaffold :private
      class_eval(&rules) if rules
    end
    (@throwaway ||= []) << model
    model
  end

  teardown { (@throwaway || []).each { |model| model.instance_variable_set(:@vs_scaffolded, false) } } # out of other tests' screens

  test "scaffold :private: no Authorizable; the model's own rules decide" do
    custom = private_model('CustomRules') do
      # an app's own authorization, not the gem's permissions: signed-in users read, nobody writes
      def self.authorized_query(user, permission = 'read', options = {}) = user.is_a?(VueScaffold::User) && permission.to_s == 'read' ? unscoped : none
      def self.authorized_for?(user, permission = 'read', options = {}) = user.is_a?(VueScaffold::User) && permission.to_s == 'read'
      def authorized_for?(user, permission = 'read', options = {}) = self.class.authorized_for?(user, permission, options)
    end
    assert_not custom.include?(VueScaffold::Authorizable)
    assert custom.list_authorized_for?(data.member)
    assert_not custom.list_authorized_for?(nil)
    assert_not custom.update_authorized_for?(data.member, custom.new)
  end

  test 'scaffold :private with no rules at all is for site admins only' do
    bare = private_model('NoRules')
    assert bare.vs_unruled?
    assert_not bare.list_authorized_for?(nil)                 # visitors
    assert_not bare.list_authorized_for?(data.member)     # users
    assert_not bare.create_authorized_for?(data.member)
    assert bare.list_authorized_for?(data.admin)              # site admins
    assert bare.delete_authorized_for?(data.admin, bare.new)
  end

  test 'the gem models bring their own rules (scaffold :private)' do
    [ VueScaffold::User, VueScaffold::Group, VueScaffold::Membership, VueScaffold::Permission, VueScaffold::Audit, VueScaffold::Comment, VueScaffold::Session, VueScaffold::Configuration, VueScaffold::Menu, VueScaffold::Help, VueScaffold::Language, VueScaffold::Translation ].each do |model|
      assert model.vs_features.include?(:private), model.name
      assert_not model.vs_unruled?, model.name
    end
  end

  test "scaffold :public is gone: what visitors may do is granted to the Anonymous group" do
    error = assert_raises(ArgumentError) { Class.new(ApplicationRecord) { self.table_name = 'public.open_tags'; def self.name = 'Old'; scaffold :public } }
    assert_match(/grant the Anonymous group/, error.message)
  end

  test "deleting a public parent does not take protected children with it" do
    reply = visit(:delete, "/en/open_parents/#{@parent.id}")
    assert_match(/Secret child, which you may not delete/, reply.body.dig('_message_', 'text').to_s) # (named by its model: the visitor can't read it)
    assert_no_match(/TOP-SECRET/, reply.body.to_json)
    assert OpenParent.exists?(@parent.id)
    assert SecretChild.exists?(@child.id)
    sign_in(data.admin)                                                     # an admin may: both go
    assert_equal 200, scaffold(:delete, "/en/open_parents/#{@parent.id}").status
    assert_not SecretChild.exists?(@child.id)
  end

  test "recovering a public parent does not bring back protected children" do
    sign_in(data.admin)
    scaffold(:delete, "/en/open_parents/#{@parent.id}")
    audit = VueScaffold::Audit.find_by!(item_type: 'OpenParent', item_id: @parent.id, event: 'deleted')
    reply = visit(:post, "/en/open_parents/#{audit.id}/recycle_recover")
    assert_match(/Secret child, which you may not recover/, reply.body.dig('_message_', 'text').to_s)
    assert_no_match(/TOP-SECRET/, reply.body.to_json)
    assert_not OpenParent.exists?(@parent.id)
    assert_not SecretChild.exists?(@child.id)
    scaffold(:post, "/en/open_parents/#{audit.id}/recycle_recover")         # an admin may: both come back
    assert SecretChild.exists?(@child.id)
  end

  test "a public parent's searches do not reveal protected children" do
    assert_equal 0, items(visit(:get, '/en/open_parents', search('secret_children', 'TOP-SECRET'))).size
    assert_equal 0, items(visit(:get, '/en/open_parents', { _searching_: { text: 'TOP-SECRET' } })).size # the text search too
    assert_equal 1, items(visit(:get, '/en/open_parents', { _searching_: { text: 'open parent' } })).size  # its own columns still match
    sign_in(data.admin)
    assert_equal 1, items(scaffold(:get, '/en/open_parents', search('secret_children', 'TOP-SECRET'))).size
  end

  test "a public parent counts only the children the user may read" do
    assert_equal 0, items(visit(:get, '/en/open_parents')).first.dig('secret_children', 'value')
    show = visit(:get, "/en/open_parents/#{@parent.id}").body['_panel_']['components'].find { |c| c['column'] == 'secret_children' }
    assert_equal 0, show['value']
    sign_in(data.admin)
    assert_equal 1, items(scaffold(:get, '/en/open_parents')).first.dig('secret_children', 'value')
  end

  test 'a public child shows a protected parent only to whoever may read it' do
    tag = OpenTag.create!(name: 'tag', project: data[:project])
    row = items(visit(:get, '/en/open_tags')).find { |item| item['id'] == tag.id }
    assert_equal [ nil, nil, nil ], row['project'].values_at('value', 'id', 'link')
    show = visit(:get, "/en/open_tags/#{tag.id}").body['_panel_']['components'].find { |c| c['column'] == 'project' }
    assert_nil show['value']
    sign_in(data.admin)
    assert_equal 'Apollo', items(scaffold(:get, '/en/open_tags')).find { |item| item['id'] == tag.id }.dig('project', 'value')
  end

  test "a child opened to visitors goes where the Anonymous group's create allows, as for any group" do
    # model-wide create (a grant on the model itself): anywhere, a parent the visitor can't read included
    assert_equal 201, visit(:post, '/en/open_tags', { name: 'anywhere', project_id: data[:project].id }).status
    # create granted below some parents only: under those only
    VueScaffold::Permission.where(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, item_type: 'OpenTag', name: 'create').destroy_all
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'create', item: data[:other_project], permissible_self: false, permissible_descendants: true, enabled: true)
    assert_includes [ 401, 403 ], visit(:post, '/en/open_tags', { name: 'planted', project_id: data[:project].id }).status
    assert_not OpenTag.exists?(name: 'planted')
    assert_equal 201, visit(:post, '/en/open_tags', { name: 'allowed', project_id: data[:other_project].id }).status
  end
end

# A public parent with a child that brings its own rules (scaffold :private):
# the child's own answers hold everywhere the parent reaches it.
class PublicParentPrivateChildTest < ScaffoldTestCase
  setup do
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.public_parents (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.private_children (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, public_parent_id uuid REFERENCES public.public_parents(id),
        owner_id uuid, secret varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
    SQL
    define_models
    [ PublicParent, PrivateChild ].each do |model|
      model.instance_variable_set(:@vs_scaffolded, true)
      model.reset_column_information
      VueScaffold::Auditable.ensure_column(model)
    end
    VueScaffold::Paths.reset!
    VueScaffold::Model.clear_configs
    open_to_visitors(PublicParent)
    @owner = VueScaffold::User.create!(login: 'owner', name: 'Owner', email: 'owner@example.org', password: GemData::PASSWORD, enabled: true)
    @stranger = VueScaffold::User.create!(login: 'stranger', name: 'Stranger', email: 'stranger@example.org', password: GemData::PASSWORD, enabled: true)
    @parent = PublicParent.create!(name: 'public parent')
    @child = PrivateChild.create!(public_parent: @parent, owner: @owner, secret: 'OWNERS-EYES-ONLY')
  end

  teardown do
    [ PublicParent, PrivateChild ].each { |model| model.instance_variable_set(:@vs_scaffolded, false) }
    VueScaffold::Paths.reset!
    %w[public.public_parents public.private_children].each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) }
  end

  def define_models
    return if Object.const_defined?(:PublicParent)
    Object.const_set(:PublicParent, Class.new(ApplicationRecord) do
      self.table_name = 'public.public_parents'
      scaffold :auditing # (opened to visitors: open_to_visitors, the Anonymous group's grants)
      def to_label = name
      def self.vs_config
        { list: { columns: [ :name, :private_children ] }, show: { columns: [ :name, :private_children ] },
          columns: { private_children: { search_sql: 'private_children.secret' } },
          search: { columns: [ :name ], optional_columns: [ :private_children ], text: [ :name, :private_children ] } }
      end
    end)
    Object.const_set(:PrivateChild, Class.new(ApplicationRecord) do
      self.table_name = 'public.private_children'
      scaffold :private, :auditing
      belongs_to :public_parent, optional: true, inverse_of: :private_children
      belongs_to :owner, class_name: 'VueScaffold::User', optional: true
      def to_label = secret
      # its own rules: owners read their own; only site admins delete or recover; visitors nothing
      def self.authorized_query(user, permission = 'read', options = {})
        return none unless user.is_a?(VueScaffold::User) && user.enabled
        return unscoped if user.admin?
        permission.to_s == 'read' ? unscoped.where(owner_id: user.id) : none
      end
      def self.authorized_for?(user, permission = 'read', options = {}) = user.is_a?(VueScaffold::User) && user.enabled && (user.admin? || permission.to_s == 'read')
      def authorized_for?(user, permission = 'read', options = {}) = self.class.authorized_query(user, permission).exists?(id: id)
      def self.recycle_scope(user, audits, permission = 'recycle') = user.is_a?(VueScaffold::User) && user.admin? ? audits : audits.none
    end)
    PublicParent.has_many :private_children, inverse_of: :public_parent, dependent: :destroy
  end

  def visit(verb, request_path, params = {})
    @visitor ||= ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: {})
    params = params.to_h { |k, v| [ k.to_s, k.to_s.match?(/\A_(searching|sorting|pagination|nesting|refresh)_\z/) && !v.is_a?(String) ? v.to_json : v ] }
    result = VueScaffold::Cable::Dispatcher.new(session_record: @visitor, ip: '192.0.2.7', base_url: 'http://www.example.com', client: 'visitor')
                                         .call(path: request_path, verb: verb.to_s.upcase, params: params)
    Result.new(status: result.status, status_text: result.status_text, body: result.json.nil? ? nil : JSON.parse(result.json.to_json))
  end

  def as(user) = (reset!; sign_in(user))
  def items(result) = result.body.dig('_scaffold_', 'items')
  def search(value) = { _searching_: { text: '', columns: { 'private_children' => { 'operator' => 'contains', 'value1' => value } } } }
  def children_count(result) = items(result).first.dig('private_children', 'value')

  test 'the child keeps its own rules, without the gem permissions' do
    assert PrivateChild.vs_features.include?(:private)
    assert_not PrivateChild.include?(VueScaffold::Authorizable)
    assert_equal 401, visit(:get, '/en/private_children').status
    as(@stranger)
    assert_empty items(scaffold(:get, '/en/private_children'))
    as(@owner)
    assert_equal [ @child.id ], items(scaffold(:get, '/en/private_children')).map { |row| row['id'] }
  end

  test "deleting the public parent does not take the private child with it, unless the child's rules allow" do
    reply = visit(:delete, "/en/public_parents/#{@parent.id}")
    assert_match(/Private child, which you may not delete/, reply.body.dig('_message_', 'text').to_s)
    assert_no_match(/OWNERS-EYES-ONLY/, reply.body.to_json)
    as(@owner) # reads it, may not delete it: named
    reply = scaffold(:delete, "/en/public_parents/#{@parent.id}")
    assert_match(/OWNERS-EYES-ONLY, which you may not delete/, reply.body.dig('_message_', 'text').to_s)
    assert PublicParent.exists?(@parent.id)
    assert PrivateChild.exists?(@child.id)
    as(data.admin)
    assert_equal 200, scaffold(:delete, "/en/public_parents/#{@parent.id}").status
    assert_not PrivateChild.exists?(@child.id)
  end

  test "recovering the public parent does not bring the private child back, unless the child's rules allow" do
    as(data.admin)
    scaffold(:delete, "/en/public_parents/#{@parent.id}")
    audit = VueScaffold::Audit.find_by!(item_type: 'PublicParent', item_id: @parent.id, event: 'deleted')
    reply = visit(:post, "/en/public_parents/#{audit.id}/recycle_recover")
    assert_match(/Private child, which you may not recover/, reply.body.dig('_message_', 'text').to_s)
    assert_no_match(/OWNERS-EYES-ONLY/, reply.body.to_json)
    as(@owner)
    scaffold(:post, "/en/public_parents/#{audit.id}/recycle_recover")
    assert_not PublicParent.exists?(@parent.id)
    assert_not PrivateChild.exists?(@child.id)
    as(data.admin)
    scaffold(:post, "/en/public_parents/#{audit.id}/recycle_recover")
    assert PrivateChild.exists?(@child.id)
  end

  test "the public parent's searches match the private child only for whoever may read it" do
    assert_equal 0, items(visit(:get, '/en/public_parents', search('OWNERS-EYES'))).size
    assert_equal 0, items(visit(:get, '/en/public_parents', { _searching_: { text: 'OWNERS-EYES' } })).size
    as(@stranger)
    assert_equal 0, items(scaffold(:get, '/en/public_parents', search('OWNERS-EYES'))).size
    as(@owner)
    assert_equal 1, items(scaffold(:get, '/en/public_parents', search('OWNERS-EYES'))).size
  end

  test "the public parent counts the private children each user may read" do
    assert_equal 0, children_count(visit(:get, '/en/public_parents'))
    show = visit(:get, "/en/public_parents/#{@parent.id}").body['_panel_']['components'].find { |c| c['column'] == 'private_children' }
    assert_equal 0, show['value']
    as(@stranger)
    assert_equal 0, children_count(scaffold(:get, '/en/public_parents'))
    as(@owner)
    assert_equal 1, children_count(scaffold(:get, '/en/public_parents'))
  end
end

# A parent with its own rules (scaffold :private) and a public child: the
# child's screens show, offer and match the parent only for whoever may read
# it, and attach children only to parents the user may read; the parent's
# own rules decide its delete and recovery, which take public children along.
class PrivateParentPublicChildTest < ScaffoldTestCase
  setup do
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.private_parents (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, owner_id uuid, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.public_children (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, private_parent_id uuid REFERENCES public.private_parents(id),
        text varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
    SQL
    define_models
    [ PrivateParent, PublicChild ].each do |model|
      model.instance_variable_set(:@vs_scaffolded, true)
      model.reset_column_information
      VueScaffold::Auditable.ensure_column(model)
    end
    VueScaffold::Paths.reset!
    VueScaffold::Model.clear_configs
    open_to_visitors(PublicChild)
    @owner = VueScaffold::User.create!(login: 'owner', name: 'Owner', email: 'owner@example.org', password: GemData::PASSWORD, enabled: true)
    @stranger = VueScaffold::User.create!(login: 'stranger', name: 'Stranger', email: 'stranger@example.org', password: GemData::PASSWORD, enabled: true)
    @parent = PrivateParent.create!(owner: @owner, name: 'OWNERS-PROJECT')
    @child = PublicChild.create!(private_parent: @parent, text: 'a public note')
  end

  teardown do
    [ PrivateParent, PublicChild ].each { |model| model.instance_variable_set(:@vs_scaffolded, false) }
    VueScaffold::Paths.reset!
    %w[public.private_parents public.public_children].each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) }
  end

  def define_models
    return if Object.const_defined?(:PrivateParent)
    Object.const_set(:PrivateParent, Class.new(ApplicationRecord) do
      self.table_name = 'public.private_parents'
      scaffold :private, :auditing
      belongs_to :owner, class_name: 'VueScaffold::User', optional: true
      def to_label = name
      # its own rules: owners handle their own; site admins everything; visitors nothing
      def self.authorized_query(user, permission = 'read', options = {})
        return none unless user.is_a?(VueScaffold::User) && user.enabled
        return unscoped if user.admin?
        %w[read update delete recycle recover].include?(permission.to_s) ? unscoped.where(owner_id: user.id) : none
      end
      def self.authorized_for?(user, permission = 'read', options = {}) = user.is_a?(VueScaffold::User) && user.enabled
      # by its attributes: also asked about records not saved yet (New, a recovery)
      def authorized_for?(user, permission = 'read', options = {})
        return false unless user.is_a?(VueScaffold::User) && user.enabled
        user.admin? || (%w[read update delete recycle recover].include?(permission.to_s) && owner_id == user.id)
      end
      def self.recycle_scope(user, audits, permission = 'recycle')
        return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
        user.admin? ? audits : audits.where("audits.data -> 'attributes' ->> 'owner_id' = ?", user.id.to_s)
      end
    end)
    Object.const_set(:PublicChild, Class.new(ApplicationRecord) do
      self.table_name = 'public.public_children'
      scaffold :auditing # (opened to visitors: open_to_visitors, the Anonymous group's grants)
      belongs_to :private_parent, optional: true, inverse_of: :public_children
      def to_label = text
      def self.vs_config
        { list: { columns: [ :text, :private_parent ] }, create: { columns: [ :text, :private_parent ] }, show: { columns: [ :text, :private_parent ] },
          columns: { private_parent: { search_sql: 'private_parents.name' } },
          search: { columns: [ :text ], optional_columns: [ :private_parent ], text: [ :text, :private_parent ] } }
      end
    end)
    PrivateParent.has_many :public_children, inverse_of: :private_parent, dependent: :destroy
  end

  def visit(verb, request_path, params = {})
    @visitor ||= ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: {})
    params = params.to_h { |k, v| [ k.to_s, k.to_s.match?(/\A_(searching|sorting|pagination|nesting|refresh)_\z/) && !v.is_a?(String) ? v.to_json : v ] }
    result = VueScaffold::Cable::Dispatcher.new(session_record: @visitor, ip: '192.0.2.7', base_url: 'http://www.example.com', client: 'visitor')
                                         .call(path: request_path, verb: verb.to_s.upcase, params: params)
    Result.new(status: result.status, status_text: result.status_text, body: result.json.nil? ? nil : JSON.parse(result.json.to_json))
  end

  def as(user) = (reset!; sign_in(user))
  def items(result) = result.body.dig('_scaffold_', 'items')
  def parent_cell(result) = items(result).find { |row| row['id'] == @child.id }['private_parent']
  def parent_choices(result) = result.body['_panel_']['components'].find { |c| c['column'] == 'private_parent' }.dig('options', 'select').to_h.keys
  def search(value) = { _searching_: { text: '', columns: { 'private_parent' => { 'operator' => 'contains', 'value1' => value } } } }

  test "the public child shows the private parent's name only to whoever may read it" do
    assert_nil parent_cell(visit(:get, '/en/public_children'))['value']
    assert_nil visit(:get, "/en/public_children/#{@child.id}").body['_panel_']['components'].find { |c| c['column'] == 'private_parent' }['value']
    as(@stranger)
    assert_nil parent_cell(scaffold(:get, '/en/public_children'))['value']
    as(@owner)
    assert_equal 'OWNERS-PROJECT', parent_cell(scaffold(:get, '/en/public_children'))['value']
  end

  test "the public child's form offers only the private parents the user may read" do
    assert_empty parent_choices(visit(:get, '/en/public_children/new'))
    as(@stranger)
    assert_empty parent_choices(scaffold(:get, '/en/public_children/new'))
    as(@owner)
    assert_equal [ @parent.id ], parent_choices(scaffold(:get, '/en/public_children/new'))
  end

  test "children opened to visitors go where the Anonymous group's create allows, as for any group (model-wide: under any parent)" do
    assert_equal 201, visit(:post, '/en/public_children', { text: 'anywhere', private_parent_id: @parent.id }).status
    VueScaffold::Permission.where(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, item_type: 'PublicChild', name: 'create').destroy_all # (through the model: everyone's cached rights rebuilt)
    assert_includes [ 401, 403 ], visit(:post, '/en/public_children', { text: 'planted', private_parent_id: @parent.id }).status # no create: none
    assert_not PublicChild.exists?(text: 'planted')
  end

  test "the public child's searches match the private parent only for whoever may read it" do
    assert_equal 0, items(visit(:get, '/en/public_children', search('OWNERS-PROJECT'))).size
    assert_equal 0, items(visit(:get, '/en/public_children', { _searching_: { text: 'OWNERS-PROJECT' } })).size
    as(@stranger)
    assert_equal 0, items(scaffold(:get, '/en/public_children', search('OWNERS-PROJECT'))).size
    as(@owner)
    assert_equal 1, items(scaffold(:get, '/en/public_children', search('OWNERS-PROJECT'))).size
  end

  test "the private parent's rules decide its delete and recovery, which take public children along" do
    assert_equal 401, visit(:delete, "/en/private_parents/#{@parent.id}").status
    as(@stranger)
    assert_equal 403, scaffold(:delete, "/en/private_parents/#{@parent.id}").status
    assert PrivateParent.exists?(@parent.id)
    as(@owner)
    assert_equal 200, scaffold(:delete, "/en/private_parents/#{@parent.id}").status
    assert_not PrivateParent.exists?(@parent.id)
    assert_not PublicChild.exists?(@child.id) # public: anyone's to delete
    audit = VueScaffold::Audit.find_by!(item_type: 'PrivateParent', item_id: @parent.id, event: 'deleted')
    assert_equal 200, scaffold(:post, "/en/private_parents/#{audit.id}/recycle_recover").status
    assert PrivateParent.exists?(@parent.id)
    assert PublicChild.exists?(@child.id)
  end
end
