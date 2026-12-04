require 'test_helper'

# What users type can't carry script or markup to whoever sees it: text is
# kept as typed and escaped where it's shown; editor (and html: true)
# columns keep the editor's own markup (VueScaffold::SafeHtml). Also menu links, the dropdowns of models with no rules
# and the language redirect.
class SafeValuesTest < ScaffoldTestCase
  test 'text is kept as typed, and escaped in the HTML the server builds' do
    sign_in(data.member)
    fake = '<div style="position:fixed;inset:0"><form action="https://evil.example"><input type="password"></form></div>Session expired'
    assert_equal 200, scaffold(:put, "/en/users/#{data.member.id}", { name: fake, lock_version: data.member.reload.lock_version }).status
    assert_equal fake, data.member.reload.name                             # stored as typed (shown as text)
    [ 'John <john@example.com>', 'a<b && c>d', '{"k":"x<y"}', 'Tom & Jerry' ].each do |text|
      data[:task].update!(name: text)
      assert_equal text, data[:task].reload.name
    end
    # a batch's message names the rows it skipped: escaped
    data[:task].update!(name: '<img src=x onerror=alert(1)>Launch')
    stale = { id: data[:task].id, lock_version: data[:task].lock_version - 1, label: '<b>forged</b>' }
    gone = { id: SecureRandom.uuid, lock_version: 0, label: '<script>alert(2)</script>' }
    text = scaffold(:put, '/en/tasks/0', { _batch_: [ stale, gone ], priority: 3 }).body.dig('_message_', 'text')
    assert_includes text, '&lt;img src=x onerror=alert(1)&gt;Launch'
    assert_includes text, '&lt;script&gt;alert(2)&lt;/script&gt;'
    assert_not_includes text, '<img'
    assert_not_includes text, '<script'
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
    assert_equal '<i>Tips</i>', help.title                                  # (a plain column of the same record: as typed, shown as text)
    %w[<script alert(1) display:none onerror javascript: evil.example <form <input <svg position].each { |bad| assert_not_includes content, bad }
    assert_includes content, '<h2 class="title is-2">Tips</h2>'
    assert_includes content, '<p style="text-align:center;color:#f00">Hi <strong>there</strong></p>'
    assert_includes content, '<a href="https://example.com" target="_blank" rel="noopener noreferrer">good</a>'
    assert_includes content, '<iframe src="https://www.youtube-nocookie.com/embed/abc"></iframe>'
    assert_includes content, '<img src="x">'
  end

  test 'editor content keeps its own classes, never the layout ones that draw over the page' do
    help = VueScaffold::Help.create!(name: 'overlay', title: 'Overlay', content: <<~HTML)
      <div class="modal is-active"><div class="modal-content is-overlay"><a class="button is-primary" href="https://evil.example">Session expired</a></div></div>
      <div class="notification is-info">Note</div><pre class="language-ruby"><code>x</code></pre><table class="table is-bordered"><tbody><tr><td>a</td></tr></tbody></table>
      <p style="margin-top: -500px; color: red">up</p><div style="height: 100vh; text-align: center">tall</div>
    HTML
    content = help.reload.content
    %w[modal is-active is-overlay button -500px 100vh].each { |bad| assert_not_includes content, bad }
    assert_includes content, 'class="notification is-info"'
    assert_includes content, 'class="language-ruby"'
    assert_includes content, 'class="table is-bordered"'
    assert_includes content, 'color:red'
    assert_includes content, 'text-align:center'
  end

  test 'update_columns sanitizes HTML columns too' do
    help = VueScaffold::Help.create!(name: 'raw', title: 'Raw', content: '<p>x</p>')
    help.update_columns(content: '<div class="modal is-active"><script>alert(1)</script>hi</div>')
    assert_equal '<div>hi</div>', help.reload.content
  end

  test 'translations keep their markup (html: true), without what runs' do
    translation = VueScaffold::Translation.unscoped.find_or_initialize_by(code: 'en', key: 'security.texts.login_locked')
    translation.update!(value: 'Too many failed attempts.<br>Account locked!<script>alert(1)</script>')
    assert_equal 'Too many failed attempts.<br>Account locked!', translation.reload.value
    translation.update!(value: 'Terms & Conditions<br>Read them')  # nothing to remove: kept as typed (no &amp;)
    assert_equal 'Terms & Conditions<br>Read them', translation.reload.value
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
    assert_nil stored.url                               # not sent
    assert stored.reload.update(label: 'Older')         # still saved when its link is left as it is
    assert_not stored.update(link: 'javascript:alert(2)')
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
    [ { host: 'evil.example', protocol: 'https' }, { script_name: '//evil.example' }, { original_script_name: '//evil.example' },
      { params: { host: 'evil.example' } }, { port: 8443, anchor: 'x' } ].each do |query|
      get '/xx/login', params: query
      assert_response :redirect, query.inspect  # (before: a redirect off the site, blocked by Rails: 500)
      assert_match %r{\A/login\?[^/]}, response.headers['Location'], query.inspect # relative: this site's path, the query carried as it is
    end
    get '/xx/login', params: { code: 'abc', state: 'xyz' } # a callback keeps its code and state (SSO)
    assert_equal '/login?code=abc&state=xyz', response.headers['Location']
  end

  test 'the language redirect is always a path of this site, never //host' do
    context = Object.new.extend(VueScaffold::RequestContext)
    { '//evil.example/x' => '/de/evil.example/x', '/\\evil.example' => '/de/evil.example', '/\\/evil.example' => '/de/evil.example', '/en//evil.example' => '/de/evil.example' }.each do |path, expected|
      context.define_singleton_method(:request) { Struct.new(:path, :query_string).new(path, '') }
      from = path.start_with?('/en/') ? 'en' : ''
      assert_equal expected, context.send(:localized_path, from, 'de'), path
      assert_not context.send(:localized_path, from, nil).start_with?('//'), path
    end
  end
end
