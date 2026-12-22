require 'test_helper'

# The README's "Integrating an app with existing users", run as written (its code blocks
# read from the README): an app's own users moved into admin.users, the User
# alias, and the app's columns and logic added to VueScaffold::User.
#
# Including a concern into VueScaffold::User can't be undone, so the example
# runs in a forked process, in a transaction that it rolls back.
class AppUsersExampleTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  README = File.read(File.expand_path('../../docs/authentication.md', __dir__)) # (the documentation's page)
  SECTION = README[/^## Integrating an app with existing users.*?(?=^## |\z)/m] or raise 'app users section not found'
  BLOCKS = SECTION.scan(/```ruby\n(.*?)```/m).flatten
  MOVE = BLOCKS.find { |b| b.include?('class MoveUsersToVueScaffold') }
  ADD_COLUMNS = BLOCKS.find { |b| b.include?('class AddPhoneToUsers') }
  CONCERN = BLOCKS.find { |b| b.start_with?('# app/models/concerns/user_extensions.rb') }
  PREPARE = BLOCKS.select { |b| b.start_with?('Rails.application.config.to_prepare') }
  ALIAS = BLOCKS.find { |b| b.include?("config.alias_user = 'User'") && !b.include?('UserExtensions') }

  test 'the README code blocks are found' do
    assert MOVE && ADD_COLUMNS && CONCERN && ALIAS
    assert_equal 1, PREPARE.size
  end

  test 'existing users move into admin.users, then the app extends VueScaffold::User' do
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      begin
        ActiveRecord::Base.establish_connection
        ActiveRecord::Base.transaction do
          run_example
          raise ActiveRecord::Rollback
        end
        writer.write('ok')
      rescue Exception => e # rubocop:disable Lint/RescueException
        writer.write("#{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}")
      ensure
        writer.close
        exit!(0)
      end
    end
    writer.close
    Process.wait(pid)
    assert_equal 'ok', reader.read
  end

  private

  def connection = ActiveRecord::Base.connection

  def run_example
    digest = BCrypt::Password.create('legacy-secret', cost: BCrypt::Engine::MIN_COST)
    connection.execute(<<~SQL)
      CREATE TABLE public.users (id bigserial PRIMARY KEY, username varchar, full_name varchar, email varchar NOT NULL,
        encrypted_password varchar, is_admin boolean NOT NULL DEFAULT false, locked_at timestamp(6), phone varchar,
        created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.posts (id bigserial PRIMARY KEY, title varchar, author_id bigint REFERENCES public.users(id));
      CREATE INDEX index_posts_on_author_id ON public.posts (author_id);
      CREATE TABLE public.orders (id bigserial PRIMARY KEY, user_id bigint REFERENCES public.users(id));
      CREATE TABLE public.departments (id bigserial PRIMARY KEY, name varchar NOT NULL);
      INSERT INTO public.users (id, username, full_name, email, encrypted_password, is_admin, locked_at, phone, created_at, updated_at) VALUES
        (7, 'jane', 'Jane Doe', 'Jane@Example.com', '#{digest}', true, NULL, '+1 555 0100', now(), now()),
        (8, NULL, NULL, 'bob@example.com', NULL, false, now(), NULL, now(), now());
      INSERT INTO public.posts (title, author_id) VALUES ('Hello', 7), ('Again', 7), ('Bob', 8);
      INSERT INTO public.orders (user_id) VALUES (8);
    SQL

    Object.class_eval(MOVE)
    ActiveRecord::Migration.suppress_messages { VueScaffold::Replication::WriteCheck.unchecked { MoveUsersToVueScaffold.new.migrate(:up) } } # (a migration before replication is set up: one database)
    VueScaffold::User.reset_column_information

    jane = VueScaffold::User.find_by!(login: 'jane')
    check(jane.name == 'Jane Doe' && jane.email == 'jane@example.com' && jane.admin && jane.enabled, 'jane copied')
    check(jane.phone == '+1 555 0100', 'phone copied')
    check(jane.authenticate('legacy-secret'), 'bcrypt hash signs in with the old password')
    bob = VueScaffold::User.find_by!(login: 'bob@example.com')
    check(bob.name == 'bob@example.com' && !bob.enabled && bob.password_digest.nil?, 'bob copied')
    check(connection.select_values("SELECT author_id FROM posts WHERE title <> 'Bob'").uniq == [ jane.id ], 'posts point to jane')
    check(connection.select_value('SELECT user_id FROM orders') == bob.id, 'orders point to bob')
    check(connection.column_exists?(:posts, :author_id, :uuid) && connection.index_exists?(:posts, :author_id), 'author_id is an indexed uuid')
    check(connection.foreign_keys(:posts).any? { |fk| fk.to_table == 'admin.users' && fk.column == 'author_id' }, 'posts foreign key')
    check(!connection.column_exists?('admin.users', :legacy_id), 'legacy_id dropped')
    check(connection.table_exists?('public.legacy_users') && !connection.table_exists?('public.users'), 'old table renamed')

    # the app's own columns, logic and the User alias
    connection.remove_column 'admin.users', :phone # the next migration adds it again
    Object.class_eval(ADD_COLUMNS)
    ActiveRecord::Migration.suppress_messages { AddPhoneToUsers.new.migrate(:up) }
    VueScaffold::User.reset_column_information
    Object.class_eval(<<~RUBY)
      class Department < ActiveRecord::Base
        self.table_name = 'public.departments'
      end
      class Post < ActiveRecord::Base
        self.table_name = 'public.posts'
        belongs_to :author, class_name: 'VueScaffold::User'
      end
    RUBY
    Object.class_eval(CONCERN)
    check(!Object.const_defined?(:User, false), 'no alias before alias_user is set')
    PREPARE.first.sub('Rails.application.config.to_prepare do', 'begin').then { |code| Object.class_eval(code) }

    check(User.equal?(VueScaffold::User), 'User is the alias')
    VueScaffold.apply_user_alias! # what the engine does after a reload
    check(User.equal?(VueScaffold::User), 'alias applied again')
    jane = User.find_by!(login: 'jane')
    jane.update!(department: Department.create!(name: 'Sales'), phone: '+1 555 0199')
    check(jane.reload.display_name == 'Jane Doe (Sales)', 'concern method')
    check(jane.posts.count == 2 && Post.find_by(title: 'Hello').author == jane, 'associations both ways')
    jane.phone = 'call me'
    check(!jane.valid? && jane.errors.key?(:phone), 'concern validation')
    config = User.vs_config
    check(config[:list][:columns].last(2) == [ :phone, :department ], 'list columns added')
    check(config[:create][:groups].first[:columns].include?(:phone), 'form group column added')
    check(config[:list][:columns].include?(:memberships), 'gem columns kept')
    check(User.vs_secret_columns.include?('password_digest'), 'gem secrets kept')
  end

  def check(condition, message)
    raise "failed: #{message}" unless condition
  end
end

# config.alias_user's checks, without defining a constant that stays.
class AliasUserTest < ActiveSupport::TestCase
  teardown do
    VueScaffold.config.alias_user = nil
    VueScaffold.config.aliases = nil
    %i[VsAliasProbe VsGroupProbe VsAuditProbe].each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
  end

  test 'config.aliases: any of the gem models, by its short or full name; not a model of the gem; a clash with alias_user' do
    VueScaffold.config.aliases = { 'VsGroupProbe' => :group, VsAuditProbe: 'VueScaffold::Audit' }
    VueScaffold.apply_aliases!
    assert_same VueScaffold::Group, VsGroupProbe
    assert_same VueScaffold::Audit, VsAuditProbe
    VueScaffold.apply_aliases!                                                                  # (again: kept)
    assert_same VueScaffold::Group, VsGroupProbe
    VueScaffold.config.aliases = { 'VsGroupProbe' => :application_record }
    assert_raises(ArgumentError) { VueScaffold.apply_aliases! }                                 # (abstract: not a model)
    VueScaffold.config.aliases = { 'VsGroupProbe' => 'String' }
    assert_raises(ArgumentError) { VueScaffold.apply_aliases! }
    VueScaffold.config.aliases = { 'VsGroupProbe' => :no_such_model }
    assert_raises(ArgumentError) { VueScaffold.apply_aliases! }
    VueScaffold.config.alias_user = 'VsAliasProbe'
    VueScaffold.config.aliases = { 'VsAliasProbe' => :group }
    assert_match(/also config.alias_user/, assert_raises(ArgumentError) { VueScaffold.apply_aliases! }.message)
  end

  test 'defines the name, keeps it on a second call, and refuses a class of the app' do
    VueScaffold.config.alias_user = 'VsAliasProbe'
    VueScaffold.apply_user_alias!
    assert_same VueScaffold::User, VsAliasProbe
    VueScaffold.apply_user_alias!
    assert_same VueScaffold::User, VsAliasProbe
    Object.send(:remove_const, :VsAliasProbe)
    Object.const_set(:VsAliasProbe, Class.new)
    error = assert_raises(ArgumentError) { VueScaffold.apply_user_alias! }
    assert_match(/already defined by the app/, error.message)
  end

  test 'a name that is not a top-level constant is refused' do
    VueScaffold.config.alias_user = 'Admin::User'
    assert_raises(ArgumentError) { VueScaffold.apply_user_alias! }
  end
end
