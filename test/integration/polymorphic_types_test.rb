require 'test_helper'

# A polymorphic belongs_to's types: the models declaring it (a has_many or
# has_one `as:` it), each association its own. Links (test/dummy) have a
# target (a project or a task) and a holder (a badge).
class PolymorphicTypesTest < ScaffoldTestCase
  def field(result, column) = result.body.dig('_panel_', 'components').find { |c| c['column'] == column }
  def types(column) = field(scaffold(:get, '/en/links/new'), column).dig('options', 'select')

  test "a form offers each association's own types, by their names for people" do
    sign_in(data.admin)
    assert_equal [ %w[Project Project], %w[Task Task] ], types('target_type')
    assert_equal [ %w[Badge Badge] ], types('holder_type')
    assert_equal [ Badge ], VueScaffold::Paths.polymorphic_parents(Link, :holder)
    assert_equal [ Project, Task ], VueScaffold::Paths.polymorphic_parents(Link, :target)
  end

  test "a type's name for people (VueScaffold.human_model_name), its class name the value" do
    human = VueScaffold.method(:human_model_name)
    VueScaffold.define_singleton_method(:human_model_name) { |model, **opts| model == Task ? 'A to-do' : human.(model, **opts) }
    sign_in(data.admin)
    assert_equal [ %w[Task A\ to-do], %w[Project Project] ], types('target_type') # (by the name shown)
  ensure
    VueScaffold.singleton_class.send(:remove_method, :human_model_name)
    VueScaffold.define_singleton_method(:human_model_name, human) if human && !VueScaffold.respond_to?(:human_model_name)
  end

  test "an empty table: a group granted a project's descendants creates the first link, sees it; not a link of another project" do
    assert_equal 0, Link.count
    team = VueScaffold::Group.create!(name: 'Links', enabled: true)
    user = VueScaffold::User.create!(login: 'linker', name: 'Linker', email: 'linker@example.org', password: GemData::PASSWORD, enabled: true)
    VueScaffold::Membership.create!(group: team, user: user, enabled: true)
    %w[read create].each { |name| VueScaffold::Permission.create!(group: team, name: name, item: data[:project], permissible_self: false, permissible_descendants: true, enabled: true) }

    sign_in(user)
    assert_equal 201, scaffold(:post, '/en/links', { target_type: 'Project', target_id: data[:project].id, name: 'first' }).status
    link = Link.find_by!(name: 'first')
    assert_includes Link.authorized_query(user).pluck(:id), link.id
    assert_equal 403, scaffold(:post, '/en/links', { target_type: 'Project', target_id: data[:other_project].id, name: 'elsewhere' }).status
  end

  test "two types reaching one ancestor (a project's link, its task's link): each type's branch reaches it, neither taken for a cycle" do
    team = VueScaffold::Group.create!(name: 'Links', enabled: true)
    user = VueScaffold::User.create!(login: 'linker', name: 'Linker', email: 'linker@example.org', password: GemData::PASSWORD, enabled: true)
    VueScaffold::Membership.create!(group: team, user: user, enabled: true)
    VueScaffold::Permission.create!(group: team, name: 'read', item: data[:project], permissible_self: false, permissible_descendants: true, enabled: true)
    task = Task.create!(project: data[:project], name: 'linked')
    on_project = Link.create!(target: data[:project], name: 'on the project')
    on_task = Link.create!(target: task, name: 'on its task')
    Link.create!(target: data[:other_project], name: 'elsewhere')
    assert_equal [ on_project.id, on_task.id ].sort, Link.authorized_query(user).pluck(:id).sort
  end
end
