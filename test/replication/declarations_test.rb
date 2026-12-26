require 'test_helper'

# What replication does differently for some tables, declared in the app's
# code (Declarations), and the tests' check of the writes a cluster would
# refuse (WriteCheck), in the dummy app: projects has a unique name.
class ReplicationDeclarationsTest < ActiveSupport::TestCase
  R = VueScaffold::Replication

  # a model of its own (its declarations not left on Project for other tests)
  class Listed < ApplicationRecord
    self.table_name = 'projects'
  end

  setup do
    R::Declarations.reset!
    R::WriteCheck.enable!
  end

  teardown do
    R::Declarations.reset!
    Listed.remove_instance_variable(:@vs_replication_declaration) if Listed.vs_replication_declared?
    R::WriteCheck.enable! # (as test_helper left it: on for every test)
  end

  def project_row(name) = { name: name, active: true, lock_version: 0, created_at: Time.current, updated_at: Time.current }

  test "the models' declarations and the initializer's, with the gem's own: tables and indexes by their schema" do
    Listed.vs_local_columns :budget
    Listed.vs_unique_after_the_fact :index_projects_on_name
    Listed.vs_jsonb_whole :__vs_data__
    Listed.vs_quiet_columns :budget
    R::Declarations.declare('public.tasks', column_groups: [ %w[name project_id] ])
    lists = R::Declarations.lists
    assert_equal [ 'budget' ], lists[:local_columns]['public.projects']
    assert_equal [ 'public.index_projects_on_name' ], lists[:unique_opt_out]['public.projects']
    assert_equal [ '__vs_data__' ], lists[:jsonb_whole]['public.projects']
    assert_equal [ 'budget' ], lists[:quiet_columns]['public.projects']
    assert_equal [ %w[name project_id] ], lists[:column_groups]['public.tasks']
    assert_equal [ "#{VueScaffold::SCHEMA}.index_sessions_on_session_id" ], lists[:unique_opt_out]["#{VueScaffold::SCHEMA}.sessions"], 'the gem declares its own'
    assert_empty R::Declarations.verify(ActiveRecord::Base.connection)
  end

  test 'a declaration naming nothing in the database: refused by attaching (prepare!) and by the tests\' check' do
    Listed.vs_unique_after_the_fact :index_projects_on_title
    Listed.vs_local_columns :colour
    Listed.vs_quiet_columns :touched_at
    R::Declarations.declare('app.nothing', local_columns: %w[x])
    errors = R::Declarations.verify(ActiveRecord::Base.connection)
    assert_equal 4, errors.size
    assert_match(/public.projects: vs_quiet_columns names touched_at, not a column of it/, errors.join("\n"))
    assert_match(/public.projects: vs_unique_after_the_fact names public.index_projects_on_title, not a unique index of it \(public.index_projects_on_name\)/, errors.join("\n"))
    assert_match(/public.projects: vs_local_columns names colour/, errors.join("\n"))
    assert_match(/app.nothing: no such table/, errors.join("\n"))
    assert_raises(ArgumentError) { R::WriteCheck.enable! }
    assert_raises(ArgumentError) { R.prepare!(ActiveRecord::Base.connection) }
  end

  test "replication.yml's table lists: refused, pointing at the declarations" do
    error = assert_raises(ArgumentError) { R::Settings.new('node' => 'a', 'address' => 'x', 'unique_after_the_fact' => { 'app.x' => [ 'app.y' ] }) }
    assert_match(/unique_after_the_fact moved to the app's code.*vs_unique_after_the_fact/, error.message)
  end

  test 'writes that skip claims, setting a claimed unique value: each fails the test, saying what to do' do
    error = assert_raises(R::WriteCheck::Unclaimed) { Project.insert_all([ project_row('Bulk') ]) }
    assert_match(/Project Insert sets public.projects's unique public.index_projects_on_name without a claim: a cluster refuses it .*vs_unique_after_the_fact :index_projects_on_name.*declarations_test\.rb:\d+/, error.message)
    assert_raises(R::WriteCheck::Unclaimed) { Project.upsert_all([ project_row('Bulk') ], unique_by: :name) }
    project = Project.create!(name: 'Saved') # (a save claims first)
    project.update!(name: 'Renamed')
    assert_raises(R::WriteCheck::Unclaimed) { project.update_columns(name: 'Again') }
    project.update_columns(budget: 5) # (not the index's column)
    Project.where(id: project.id).update_all(description: 'x')
    assert_raises(R::WriteCheck::Unclaimed) { Project.where(id: project.id).update_all(name: 'All') }
    assert_raises(R::WriteCheck::Unclaimed) { ActiveRecord::Base.connection.execute("INSERT INTO projects (name, created_at, updated_at) VALUES ('raw', now(), now())") }
  end

  test "another model's save doing a raw write in its callback: checked all the same" do
    task = Task.new(name: 'kick-off')
    task.define_singleton_method(:vs_test_bulk) { Project.insert_all([ { name: 'from a callback', active: true, lock_version: 0, created_at: Time.current, updated_at: Time.current } ]) }
    Task.after_save :vs_test_bulk, if: -> { respond_to?(:vs_test_bulk) }
    assert_raises(R::WriteCheck::Unclaimed) { task.save! }
  ensure
    Task.skip_callback :save, :after, :vs_test_bulk
  end

  test 'declared after the fact, written unclaimed on purpose, or claimed first: passes' do
    Listed.vs_unique_after_the_fact :index_projects_on_name
    R::WriteCheck.enable! # (attaching reads the declarations; so does the check)
    Project.insert_all([ project_row('Declared') ])
    Listed.remove_instance_variable(:@vs_replication_declaration)
    R::WriteCheck.enable!
    ActiveRecord::Base.transaction(requires_new: true) do
      ActiveRecord::Base.connection.execute("SET LOCAL vs.unclaimed = 'on'")
      Project.insert_all([ project_row('Unclaimed') ])
    end
    assert_raises(R::WriteCheck::Unclaimed) { Project.insert_all([ project_row('After it') ]) } # (only in that transaction)
    ActiveRecord::Base.transaction(requires_new: true) do
      R::WriteCheck.claimed!('projects')
      Project.insert_all([ project_row('Claimed') ])
    end
    R::WriteCheck.unchecked { Project.insert_all([ project_row('A fixture') ]) } # (a test's own data)
    assert_equal 4, Project.where(name: [ 'Declared', 'Unclaimed', 'Claimed', 'A fixture' ]).count
  end
end
