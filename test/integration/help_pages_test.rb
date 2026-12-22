require 'test_helper'

# The help pages shipped as files (VueScaffold::Helps): loaded into the Help
# table, missing ones made, unedited ones brought up to date, edited ones
# kept (force: replaced); other languages' files as its translations
# (VueScaffold::HelpTranslation, each followed or kept on its own, edited from
# the page's Translations), shown in the user's language. A page about a screen (target) shows to who may open
# it; a section none of whose pages show isn't listed; pages link by name.
class HelpPagesTest < ScaffoldTestCase
  V = VueScaffold::Visibility

  setup do
    @dir = Dir.mktmpdir
    VueScaffold::Group.ensure_anonymous!
    %w[vi fr].each { |code| VueScaffold::Language.unscoped.find_or_create_by!(code: code) { |l| l.name = code; l.english_name = code } } # (the test app's English only)
  end

  teardown { FileUtils.remove_entry(@dir) }

  def page(locale, name, front, body)
    FileUtils.mkdir_p(File.join(@dir, locale))
    File.write(File.join(@dir, locale, "#{name}.html"), "---\n#{front.to_yaml.delete_prefix("---\n")}---\n#{body}\n")
  end

  def sync(**options) = VueScaffold::Helps.sync!(dirs: [ @dir ], **options)
  def help(name) = VueScaffold::Help.unscoped.find_by(name: name)

  test 'loaded: created; again: nothing; the file changed: updated; edited here: kept, FORCE replaces it; a page made by hand: kept' do
    page('en', 't.top', { 'title' => 'Top', 'order' => 5, 'icon' => 'fa-book', 'access' => 'signed_in' }, '<p>Top</p>')
    page('en', 't.child', { 'title' => 'Child', 'parent' => 't.top', 'access' => 'everyone', 'target' => 'Project' }, '<p>Child</p>')
    page('vi', 't.child', { 'title' => 'Con' }, '<p>Trang con</p>')
    assert_equal [ [ 't.top', 't.child', 't.child (vi)' ], [], [] ], sync.values_at(:created, :updated, :kept)
    child = help('t.child')
    assert_equal [ 't.top', V::EVERYONE, 'Project', [ [ 'vi', 'Con', '<p>Trang con</p>' ] ] ],
                 [ child.parent.name, child.access, child.target, child.translations.map { |t| [ t.code, t.title, t.content ] } ]
    assert_equal [ 'Top', 5, 'fa-book', V::SIGNED_IN ], help('t.top').attributes.values_at('title', 'order', 'icon', 'access')
    assert_equal({ created: [], updated: [], kept: [] }, sync)                                       # (as loaded: nothing to do)

    page('en', 't.child', { 'title' => 'Child page', 'parent' => 't.top', 'access' => 'everyone', 'target' => 'Project' }, '<p>Newer</p>')
    assert_equal [ 't.child' ], sync[:updated]                                                       # (nobody edited it: the newer text)
    assert_equal [ 'Child page', '<p>Newer</p>' ], help('t.child').attributes.values_at('title', 'content')

    help('t.child').update!(content: '<p>Ours</p>')                                                 # an admin's edit
    page('en', 't.child', { 'title' => 'Child page', 'parent' => 't.top', 'access' => 'everyone', 'target' => 'Project' }, '<p>Newest</p>')
    assert_equal [ 't.child' ], sync[:kept]
    assert_equal '<p>Ours</p>', help('t.child').content
    assert_equal [ 't.child' ], sync(force: true)[:updated]
    assert_equal '<p>Newest</p>', help('t.child').content

    VueScaffold::Help.create!(name: 't.hand', title: 'Ours', content: '<p>by hand</p>')
    page('en', 't.hand', { 'title' => 'Shipped' }, '<p>shipped</p>')
    page('vi', 't.hand', { 'title' => 'Giao' }, '<p>giao</p>')
    assert_equal [ 't.hand' ], sync[:kept]                                                           # (never loaded: someone's own)
    assert_equal [ 'Ours', [] ], [ help('t.hand').title, help('t.hand').translations.to_a ]          # (nor its translations)
  end

  test "a page the sanitizer changes (a link's rel, a class it doesn't keep) still follows its file; Font Awesome's icons are kept" do
    body = ->(word) { %(<p>#{word} <i class="fas fa-bars"></i> <span class="modal is-active">x</span> <a href="https://example.com" target="_blank" rel="noopener">site</a></p>) }
    page('en', 't.page', { 'title' => 'Page' }, body.('One'))
    page('vi', 't.page', { 'title' => 'Trang' }, body.('Một'))
    sync
    content = help('t.page').content
    assert_includes content, '<i class="fas fa-bars"></i>'
    assert_includes content, 'rel="noopener noreferrer"'
    assert_includes content, '<span>x</span>'
    assert_equal({ created: [], updated: [], kept: [] }, sync)                                       # (as loaded: not taken for an edit)
    page('en', 't.page', { 'title' => 'Page' }, body.('Two'))
    page('vi', 't.page', { 'title' => 'Trang' }, body.('Hai'))
    assert_equal [ [ 't.page', 't.page (vi)' ], [] ], sync.values_at(:updated, :kept)
    assert_includes help('t.page').translations.sole.content, 'Hai <i class="fas fa-bars"></i>'
  end

  test "each language on its own: an unedited one follows its file, an edited one is kept while the English still follows; a language the app hasn't: not loaded" do
    page('en', 't.page', { 'title' => 'Page' }, '<p>One</p>')
    page('vi', 't.page', { 'title' => 'Trang' }, '<p>Một</p>')
    page('ko', 't.page', { 'title' => 'Ko' }, '<p>ko</p>')                                          # (no such language here)
    sync
    assert_equal [ 'vi' ], help('t.page').translations.map(&:code)
    page('vi', 't.page', { 'title' => 'Trang' }, '<p>Một mới</p>')
    assert_equal [ 't.page (vi)' ], sync[:updated]
    vi = help('t.page').translations.sole
    assert_equal '<p>Một mới</p>', vi.content
    vi.update!(content: '<p>Của chúng tôi</p>')                                                     # a translator's edit
    page('en', 't.page', { 'title' => 'Page' }, '<p>Two</p>')
    page('vi', 't.page', { 'title' => 'Trang' }, '<p>Hai</p>')
    result = sync
    assert_equal [ [ 't.page' ], [ 't.page (vi)' ] ], result.values_at(:updated, :kept)              # (the English follows; the edited Vietnamese is kept)
    assert_equal [ '<p>Two</p>', '<p>Của chúng tôi</p>' ], [ help('t.page').content, vi.reload.content ]
    assert_equal '<p>Hai</p>', (sync(force: true); vi.reload.content)
    assert_not VueScaffold::HelpTranslation.new(help: help('t.page'), code: 'en', title: 'x').valid?   # (English: the page itself)
    assert_not VueScaffold::HelpTranslation.new(help: help('t.page'), code: 'vi', title: 'x').valid?   # (one per language)
    help('t.page').destroy!
    assert_equal 0, VueScaffold::HelpTranslation.unscoped.where(code: 'vi').joins(:help).where(helps: { name: 't.page' }).count
  end

  test "edited from the page's Translations (nested): who may edit help pages; the pane shows it" do
    page('en', 't.page', { 'title' => 'Page', 'access' => 'everyone' }, '<p>One</p>')
    sync
    page_row = help('t.page')
    sign_in(data.admin)
    nested = { parent: 'VueScaffold::Help', parent_id: page_row.id, association: 'translations' }.to_json
    assert_equal 200, scaffold(:get, '/en/help_translations', { _nesting_: nested }).status
    created = scaffold(:post, '/en/help_translations', { help_id: page_row.id, code: 'vi', title: 'Trang', content: '<p>Một<script>x</script></p>', _nesting_: nested })
    assert_equal 201, created.status, created.body.inspect
    vi = page_row.translations.sole
    assert_equal [ 'Trang', '<p>Một</p>' ], [ vi.title, vi.content ]                                # (the editor's rules: no script)
    # a help editor (grants on the pages, with their descendants) edits it; a member doesn't
    editors = VueScaffold::Group.create!(name: 'Help editors')
    %w[read update].each { |right| editors.permissions.create!(name: right, item_type: 'VueScaffold::Help', permissible_self: true, permissible_descendants: true) }
    VueScaffold::Membership.create!(group: editors, user: data.member)
    sign_in(data.member)
    edited = scaffold(:put, "/en/help_translations/#{vi.id}", { title: 'Trang mới', lock_version: vi.reload.lock_version, _nesting_: nested })
    assert_equal [ 200, 'Trang mới' ], [ edited.status, vi.reload.title ]
    editors.memberships.destroy_all
    sign_in(data.member)
    assert_not_equal 200, scaffold(:put, "/en/help_translations/#{vi.id}", { title: 'Nope', lock_version: vi.reload.lock_version, _nesting_: nested }).status
    assert_equal 'Trang mới', vi.reload.title
    vi.update!(title: 'Trang')
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'help', enabled: true)
    I18n.available_locales = I18n.available_locales + [ :vi ]
    shown = visit(:get, '/vi/helps/0/fetch', name: 't.page')
    assert_equal [ 200, 'Trang', '<p>Một</p>' ], [ shown.status, shown.body['title'], shown.body['content'] ]
  ensure
    I18n.available_locales = I18n.available_locales - [ :vi ]
  end

  test "in the user's language, else English; found by name (a page's link); searched in the language shown" do
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'help', enabled: true)
    page('en', 'home', { 'title' => 'Help', 'access' => 'everyone' }, '<p>Welcome</p>')
    page('fr', 'home', { 'title' => 'Aide' }, '<p>Bienvenue</p>')
    page('en', 't.faq', { 'title' => 'Questions', 'access' => 'everyone' }, '<p>Ask <a href="#help:home">home</a></p>')
    page('en', 't.only', { 'title' => 'English only', 'access' => 'everyone' }, '<p>unique-word</p>')
    page('fr', 't.faq', { 'title' => 'Questions fréquentes' }, '<p>En français</p>')
    sync
    available = I18n.available_locales
    I18n.available_locales = available + [ :fr ] # (the test app's English only)
    I18n.with_locale(:fr) do
      assert_equal [ 'English only', 'Questions fréquentes' ], VueScaffold::Help.generate(nil, VueScaffold::Help.all.where.not(name: 'home')).map { |i| i[:title] }.sort
      assert_equal 'Aide', help('home').local_title
      assert_equal '<p>unique-word</p>', help('t.only').local_content                               # (none in French: English)
    end
    I18n.available_locales = available
    result = visit(:get, '/en/helps/0/fetch', name: 't.faq')
    assert_equal [ 200, 'Questions' ], [ result.status, result.body['title'] ]
    assert_equal [ 'Questions' ], visit(:get, '/en/helps/0/fetch', query: 'Ask').body['items'].map { |i| i['title'] }
    assert_not_equal 200, visit(:get, '/en/helps/0/fetch', name: 'nope').status
    page('en', 't.deep', { 'title' => 'Deep', 'parent' => 't.faq', 'access' => 'everyone' }, '<p>needle</p>')
    sync
    found = visit(:get, '/en/helps/0/fetch', query: 'needle').body['items']                            # (a page under one that doesn't match: listed, under it)
    assert_equal [ 'Questions', [ 'Deep' ] ], [ found.sole['title'], found.sole['items'].map { |i| i['title'] } ]
  end

  test "a page about a screen: who may open it; a screen the app doesn't have: admins only; a section with nothing shown: not listed" do
    page('en', 't.admin', { 'title' => 'Administration', 'access' => 'signed_in', 'hide_empty' => true }, '<p>Section</p>')
    page('en', 't.config', { 'title' => 'Configurations', 'parent' => 't.admin', 'target' => 'VueScaffold::Configuration' }, '<p>c</p>')
    page('en', 't.projects', { 'title' => 'Projects', 'target' => 'Project' }, '<p>p</p>')
    page('en', 't.gone', { 'title' => 'Gone', 'access' => 'everyone', 'target' => 'NoSuchModel' }, '<p>g</p>')
    sync
    member, admin = data.member, data.admin
    assert_equal [ false, true ], [ help('t.config').accessible?(member), help('t.config').accessible?(admin) ]
    assert help('t.projects').accessible?(member)                                                   # (may open the projects)
    assert_equal [ false, true ], [ help('t.gone').accessible?(member), help('t.gone').accessible?(admin) ]
    listed = ->(user) { VueScaffold::Help.generate(user, VueScaffold::Help.all).map { |i| i[:title] } }
    assert_not_includes listed.(member), 'Administration'                                           # (none of its pages for them)
    assert_includes listed.(admin), 'Administration'
  end

  # the gem's own pages: each parses, its parent and screen exist, its links
  # lead to a page, and it comes in every language shipped
  test "the gem's pages: well formed, linked, in English and Vietnamese" do
    pages = VueScaffold::Helps.pages([ VueScaffold::Helps::GEM_PATH ])
    assert_operator pages.size, :>=, 3
    locales = Dir[File.join(VueScaffold::Helps::GEM_PATH, '*')].map { |d| File.basename(d) } - [ 'en' ]
    pages.each_value do |p|
      assert p.title.present?, "#{p.name}: no title"
      assert p.meta['parent'].nil? || pages.key?(p.meta['parent']), "#{p.name}: parent #{p.meta['parent']} isn't a page"
      if p.meta['target']
        model = p.meta['target'].split('#').first.safe_constantize
        assert model.is_a?(Class), "#{p.name}: target #{p.meta['target']} isn't a model" # (not scaffolded here, replication's without it: admins only)
      end
      ([ p.content ] + p.i18n.values.map { |t| t['content'] }).join.scan(/href="#help:([^"]+)"/).flatten.each do |link|
        assert pages.key?(link), "#{p.name}: links to #{link}, not a page"
      end
      locales.each { |locale| assert p.i18n.dig(locale, 'title').present? && p.i18n.dig(locale, 'content').present?, "#{p.name}: no #{locale} page" }
      assert_no_match(/<script|on\w+=|style=/i, p.content, "#{p.name}: scripts, handlers or styles")
    end
    locales.each do |locale|
      extra = Dir[File.join(VueScaffold::Helps::GEM_PATH, locale, '*.html')].map { |f| File.basename(f, '.html') } - pages.keys
      assert_empty extra, "#{locale} pages without an English one"
    end
    VueScaffold::Helps.sync!(dirs: [ VueScaffold::Helps::GEM_PATH ])
    assert_equal pages.size, VueScaffold::Help.where(name: pages.keys).count
    assert_equal pages.size, VueScaffold::HelpTranslation.unscoped.where(code: 'vi').count            # (each page's Vietnamese, the app having it)
  end
end
