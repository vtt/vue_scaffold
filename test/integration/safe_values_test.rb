require 'test_helper'

# What users type can't carry script or markup to whoever sees it
# (VueScaffold::SafeHtml): plain text everywhere but the editor, the editor's
# own markup there. Also menu links, the dropdowns of models with no rules
# and the language redirect.
class SafeValuesTest < ScaffoldTestCase
  test 'text columns hold plain text, whatever writes them' do
    sign_in(data.member)
    fake = '<div style="position:fixed;inset:0"><form action="https://evil.example"><input type="password"></form></div>Session expired'
    assert_equal 200, scaffold(:put, "/en/users/#{data.member.id}", { name: fake, lock_version: data.member.reload.lock_version }).status
    assert_equal 'Session expired', data.member.reload.name
    task = Task.create!(project: data[:project], name: '<<b>script>alert(1)<</b>/script>Dock') # (the console, an import, a hook)
    assert_equal 'alert(1)Dock', task.name
    task.update!(name: 'Tom & Jerry: a < b')
    assert_equal 'Tom & Jerry: a < b', task.reload.name # text stays as typed
    note = VueScaffold::Comment.create!(user: data.admin, commentable: task, text: 'see <img src=x onerror=alert(1)>here')
    assert_equal 'see here', note.text
  end

  test "editor columns keep the editor's markup, and lose what runs" do
    help = VueScaffold::Help.create!(name: 'tips', title: '<i>Tips</i>', content: <<~HTML)
      <h2 class="title is-2">Tips</h2><p style="text-align:center;color:#f00;position:fixed">Hi <strong>there</strong></p>
      <script>alert(1)</script><style>body{display:none}</style><img src="x" onerror="alert(1)">
      <a href="javascript:alert(1)">bad</a><a href="https://example.com" target="_blank">good</a>
      <div data-youtube-video=""><iframe src="https://www.youtube-nocookie.com/embed/abc"></iframe></div><iframe src="https://evil.example/"></iframe>
      <form action="https://evil.example"><input type="password"></form><svg onload="alert(1)"></svg>
    HTML
    content = help.reload.content
    assert_equal 'Tips', help.title                                         # (a plain column of the same record)
    %w[<script alert(1) display:none onerror javascript: evil.example <form <input <svg position].each { |bad| assert_not_includes content, bad }
    assert_includes content, '<h2 class="title is-2">Tips</h2>'
    assert_includes content, '<p style="text-align:center;color:#f00;">Hi <strong>there</strong></p>'
    assert_includes content, '<a href="https://example.com" target="_blank" rel="noopener noreferrer">good</a>'
    assert_includes content, '<iframe src="https://www.youtube-nocookie.com/embed/abc"></iframe>'
    assert_includes content, '<img src="x">'
  end

  test 'a menu link opens a page or a web address, never a script' do
    %w[javascript:alert(1) JavaScript:alert(1) data:text/html,x //evil.example vbscript:x].each do |link|
      assert_not VueScaffold::Menu.new(name: 'bad', label: 'Bad', link: link).valid?, link
    end
    %w[/en/page https://example.com Project VueScaffold::Configuration#clear_cache vue_scaffold_root_path].each do |link|
      menu = VueScaffold::Menu.new(name: "ok-#{link}", label: 'Ok', link: link)
      menu.valid?
      assert_empty menu.errors[:link], link
    end
    stored = VueScaffold::Menu.create!(name: 'old', label: 'Old', link: '/x')
    stored.update_columns(link: 'javascript:alert(1)') # (stored before the rule)
    assert_nil stored.url
  end

  test "a dropdown lists nothing of a model with no rules, but to site admins" do
    original = VueScaffold.method(:unruled_model?)
    VueScaffold.define_singleton_method(:unruled_model?) { |model| model == Project || original.call(model) }
    sign_in(data.member)
    field = ->(result) { result.body.dig('_panel_', 'components').find { |c| c['column'] == 'project' } }
    assert_empty field.(scaffold(:get, "/en/tasks/#{data[:task].id}/edit")).dig('options', 'select')
    as(data.admin)
    assert_not_empty field.(scaffold(:get, "/en/tasks/#{data[:task].id}/edit")).dig('options', 'select')
  ensure
    VueScaffold.define_singleton_method(:unruled_model?, original) if original
  end

  test 'the language redirect stays on this site' do
    get '/xx/login', params: { host: 'evil.example', protocol: 'https' }
    assert_response :redirect                 # (before: a redirect to the host, blocked by Rails: 500)
    assert_equal '/login', response.location # only_path: the host and protocol are not taken
  end
end
