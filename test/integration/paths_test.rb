require 'test_helper'

# Scaffold screens and commands are addressed by model (VueScaffold::Paths),
# not Rails routes: resources-style URLs, resolved from the models.
class PathsTest < ScaffoldTestCase
  def resolve(path, verb = 'GET')
    target = VueScaffold::Paths.resolve(path, verb)
    target && [ target.model.name, target.action, target.id ]
  end

  # Production (config.eager_load on) runs to_prepare, where the configs are
  # checked through the registry, before eager loading: the registry loads
  # the app's code itself either way, else it kept the few models loaded by
  # then (none: every page 404, the Sign in item among them)
  test 'the registry loads the code itself, eager_load on or off' do
    app = Rails.application
    config = app.config
    was = config.eager_load
    calls = 0
    app.singleton_class.define_method(:eager_load!) { calls += 1 }
    [ true, false ].each do |eager|
      config.eager_load = eager
      VueScaffold::Paths.reset!
      before = calls
      VueScaffold::Paths.registry
      assert_equal before + 1, calls, "eager_load #{eager}: the registry didn't load the code"
    end
  ensure
    app.singleton_class.remove_method(:eager_load!)
    config.eager_load = was
    VueScaffold::Paths.reset!
  end

  test 'resources convention below each model path' do
    id = data[:project].id
    assert_equal [ 'Project', 'index', nil ], resolve('/en/projects')
    assert_equal [ 'Project', 'create', nil ], resolve('/projects', 'POST')
    assert_equal [ 'Project', 'new', nil ], resolve('/en/projects/new')
    assert_equal [ 'Project', 'show', id ], resolve("/en/projects/#{id}")
    assert_equal [ 'Project', 'update', id ], resolve("/en/projects/#{id}", 'PATCH')
    assert_equal [ 'Project', 'destroy', id ], resolve("/en/projects/#{id}", 'DELETE')
    assert_equal [ 'Project', 'edit', id ], resolve("/en/projects/#{id}/edit")
    assert_equal [ 'Project', 'recycle_list', nil ], resolve('/en/projects/recycle_list')
    assert_equal [ 'Project', 'recycle_recover', 'x' ], resolve('/en/projects/x/recycle_recover', 'POST') # batch
    assert_equal [ 'Task', 'complete', id ], resolve("/en/tasks/#{id}/complete", 'PUT')
    assert_equal [ 'VueScaffold::Group', 'add_user', id ], resolve("/en/groups/#{id}/add_user", 'POST')
    assert_equal [ 'VueScaffold::Configuration', 'clear_cache', nil ], resolve('/en/configurations/clear_cache')
    assert_equal [ 'VueScaffold::Session', 'root', nil ], resolve('/en')
    assert_equal [ 'VueScaffold::Session', 'root', nil ], resolve('/')
  end

  test 'only the actions a model has' do
    id = data[:project].id
    assert_nil resolve('/en/nothing/here')
    assert_nil resolve('/en/sessions/recycle_list')              # no :auditing
    assert_nil resolve("/en/users/#{id}/add_user")               # another model's action
    assert_nil resolve('/en/groups/add_user')                    # a member action needs a record
    assert_nil resolve("/en/groups/#{id}/recycle_list")          # a collection action takes none
    assert_nil resolve("/en/groups/#{id}/comment", 'POST')       # not an action
    assert_nil resolve('/en/projects', 'DELETE')
  end

  test 'model URLs' do
    assert_equal '/en/projects', Project.vs_collection_path
    assert_equal '/en/projects/new', Project.vs_collection_path('new')
    assert_equal '/en/groups/:id/add_user', VueScaffold::Group.vs_member_path('add_user')
    assert_equal '/tasks', Task.vs_collection_path(locale: nil)
  end

  test 'actions served over HTTP only are answered 405 on the socket' do
    sign_in(data.admin)
    assert_equal 405, scaffold(:get, '/en/translations/download').status
    assert_equal 405, scaffold(:delete, '/en/sessions/0').status   # logout
    assert_equal 405, scaffold(:post, "/en/projects/#{data[:project].id}/import").status
    # no administrative action stays on HTTP: memberships are approved over the socket
    assert_equal 404, scaffold(:get, "/en/memberships/#{data[:membership].id}/approve").status
  end

  test 'an HTTP-only action of the app runs over HTTP' do
    sign_in(data.admin)
    file = Tempfile.new([ 'tasks', '.txt' ]); file.write("Dock\nUndock\n\n"); file.close
    post "/en/projects/#{data[:project].id}/import", params: { files: [ Rack::Test::UploadedFile.new(file.path, 'text/plain') ] }, headers: { 'Accept' => 'application/json' }
    assert_response :ok
    assert_equal %w[Dock Launch Undock], data[:project].tasks.order(:name).pluck(:name)
  ensure
    file&.unlink
  end

  test 'the page shell serves scaffold URLs; others are not found' do
    get "/en/projects/#{data[:project].id}/edit"
    assert_response :ok
    assert_select 'meta[name=?]', 'vs-session-url'
    get '/tasks'
    assert_response :ok
    get '/en/no/such/screen'
    assert_response :not_found
    get '/en/sessions/recycle_list'
    assert_response :not_found
  end

  test 'menu links name models, model actions or URLs' do
    projects = VueScaffold::Menu.new(name: 'x', link: 'Project')
    assert_equal [ Project, nil ], projects.target
    assert_equal '/projects', projects.url
    assert_equal [ VueScaffold::Configuration, 'clear_cache' ], VueScaffold::Menu.new(name: 'y', link: 'VueScaffold::Configuration#clear_cache').target
    assert_equal [ VueScaffold::Configuration, 'clear_cache' ], VueScaffold::Menu.new(name: 'z', link: 'clear_cache_configurations_path').target # route-helper style names
    assert_nil VueScaffold::Menu.new(name: 'v', link: '/').target
    assert_equal 'https://example.org', VueScaffold::Menu.new(name: 'u', link: 'https://example.org').url
    assert projects.accessible?(data.admin)
    assert projects.accessible?(data.member)                         # may list projects
    assert_not VueScaffold::Menu.new(name: 't', link: 'VueScaffold::Configuration').accessible?(data.member)
    VueScaffold::Language.find_or_create_by!(code: 'vi') { |l| l.name = 'Tiếng Việt'; l.english_name = 'Vietnamese' }
    I18n.with_locale(:vi) { assert_equal '/vi/projects', projects.url }
    download = VueScaffold::Menu.unscoped.find_by!(name: 'maintenance.i18n.translations.download')
    assert download.accessible?(data.admin)
    assert_not download.accessible?(data.member)
  end
end
