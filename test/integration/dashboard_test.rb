require 'test_helper'

# The dashboard shows the widgets the app declares, to the users allowed to
# see each one.
class DashboardTest < ScaffoldTestCase
  setup do
    @previous = VueScaffold.config.dashboard
    calls = @calls = []
    VueScaffold.config.dashboard do |d|
      d.values('Version', area: :side, admin: true) { calls << :version; { 'Release' => '1.0' } }
      d.table('Sizes', area: :right, columns: %w[Table Size]) { |user| [ [ 'users', '1 MB' ], [ 'groups', user.login ] ] }
      d.text('Broken', area: :main) { raise 'no such file' }
      d.scaffold 'Recent activity', model: 'VueScaffold::Audit', area: :main
      d.scaffold 'Settings', model: 'VueScaffold::Configuration', area: :main
      d.html('Members only', if: ->(user) { user&.login == 'member' }) { '<b>hi</b>' }
    end
  end

  teardown { VueScaffold.config.dashboard = @previous }

  def widgets = scaffold(:get, '/en').body['_dashboard_']['widgets']

  test 'admins see every widget, with its data, left then main then right' do
    sign_in(data.admin)
    list = widgets
    assert_equal %w[version broken recent_activity settings sizes], list.map { |w| w['id'] }
    assert_equal %w[left main main main right], list.map { |w| w['area'] } # :side is :left
    assert_equal({ 'Release' => '1.0' }, list[0]['data'])
    sizes = list.last
    assert_equal [ 'groups', 'admin' ], sizes['data'][1] # blocks receive the user
    assert_equal %w[Table Size], sizes['columns']
    assert_equal '/en/audits', list[2]['url']
  end

  test 'the ready-made widgets: one line each, site admins only, their data from the gem' do
    board = VueScaffold::Dashboard.new
    board.replication
    board.failed_jobs extra: ->(_user) { [ [ 2.hours.ago, 'AppJob', 'dead', "boom\nat line 1" ], [ 10.seconds.ago, 'NewerJob', 'retrying', 'oops' ] ] }
    board.sign_ins 'Who signed in', area: :right
    board.database limit: 3
    board.top_queries queries: 5, max_height: '50%'
    assert_empty board.payload(data.member)                                                    # (admins only, by default)
    widgets = board.payload(data.admin).index_by { |w| w[:id] }
    assert_equal %w[database failed_jobs replication sign_ins top_queries], widgets.keys.sort
    assert_kind_of Hash, widgets['replication'][:data]
    assert_equal [ [ 'just now', 'NewerJob', 'retrying', 'oops' ], [ '2 h ago', 'AppJob', 'dead', "boom\nat line 1" ] ], widgets['failed_jobs'][:data].first(2) # (the app's own, newest first)
    assert_equal 'Who signed in', widgets['sign_ins'][:title]
    assert_equal :right, widgets['sign_ins'][:area]
    assert_operator widgets['sign_ins'][:data]['Disabled users'], :>=, 0
    total, *largest, more = widgets['database'][:data]
    assert_equal 'Total', total.first
    assert_equal 3, largest.size
    assert(largest.all? { |name, _| name.include?('.') })                                   # (schema.table)
    assert_match(/\A\+\d+ more tables\z/, more.first)                                     # (the rest in one line, their size together)
    assert_equal({ 'Size' => 'right' }, widgets['database'][:align])                         # (sizes right-aligned)
    count = more.first[/\d+/].to_i + 3
    [ :none, 0, nil ].each do |none|                                                           # no limit: every table, no "more" line
      all = VueScaffold::Dashboard.new.tap { |b| b.database(limit: none) }.payload(data.admin).sole[:data]
      assert_equal [ count, false ], [ all.size - 1, all.last.first.start_with?('+') ], none.inspect
    end
    assert_equal 5, VueScaffold::Dashboard.new.tap { |b| b.database(tables: 4) }.payload(data.admin).sole[:data].size - 1 # (tables: the older name; + the more line)
    assert_raises(ArgumentError) { board.table('Bad align', columns: %w[A], align: { 'A' => 'up' }) { [] } }
    assert_equal %w[Calls Total Mean Rows Query], widgets['top_queries'][:columns]
    assert widgets['top_queries'][:striped]                                                  # (every other row shaded)
    assert_equal [ true, true ], [ widgets['database'][:striped], widgets['failed_jobs'][:striped] ].map { |s| s == true } if widgets['failed_jobs'] # (tables striped by default, the built-ins too)
    assert_equal true, widgets['database'][:striped]
    striped = VueScaffold::Dashboard.new.tap { |b| b.table('Plain', columns: %w[A]) { [] }; b.table('Unstriped', columns: %w[A], striped: false) { [] }; b.table('Said', columns: %w[A], striped: true) { [] } }.payload(data.admin)
    assert_equal [ true, false, true ], striped.map { |w| w[:striped] }                       # (none said: striped; striped: false: not; striped: true: as before)
    assert_nil VueScaffold::Dashboard.new.tap { |b| b.values('Values') { {} } }.payload(data.admin).sole[:striped] # (values widgets as they were)
    assert_equal '50%', widgets['top_queries'][:max_height]                                 # (its most: half the column, not a quarter)
    board.text('Fixed', max_height: '200px') { '' }
    assert_raises(ArgumentError) { board.text('Not a length', max_height: '1px; color: red') { '' } } # (a CSS length only)
    first, *top = widgets['top_queries'][:data]
    if top.empty? # (no pg_stat_statements here: what's missing said instead)
      assert_match(/pg_stat_statements/, first.last)
    else # (all of them first, then at most 5)
      assert_match(/\Aall, since /, first.last)
      assert_operator top.size, :<=, 5
    end
    masked = ->(query) { VueScaffold::Dashboard::BuiltIn.masked(query) }                    # (values a statement kept: hidden; comments, identifiers kept)
    assert_equal %q(NOTIFY "ch", '…'), masked.(%q(NOTIFY "ch", '{"id":"abc"}'))
    assert_equal %q(SELECT 1 WHERE a = '…' AND b = $1 -- the round's own), masked.(%q(SELECT 1 WHERE a = 'O''Brien' AND b = $1 -- the round's own))
    assert_equal %q(UPDATE t /* it's */ SET "it's" = '…'), masked.(%q(UPDATE t /* it's */ SET "it's" = E'a\'b'))
    assert_equal %q(DO '…' z), masked.(%q(DO $a$ x $b$ 'y' $a$ z))
    assert_equal %q(ALTER ROLE r PASSWORD '…'), masked.(%q(ALTER ROLE r PASSWORD 's3cret-cut-sh))   # (cut short: to its end)
    assert_equal [ '0.4 ms', '850 ms', '12.3 s', '4.2 min', '1.5 h' ], [ 0.4, 850, 12_300, 252_000, 5_400_000 ].map { |value| VueScaffold::Dashboard::BuiltIn.duration(value).tr("\u00a0", ' ') } # (a no-break space)
    open_to_all = VueScaffold::Dashboard.new.tap { |b| b.sign_ins(admin: false, if: ->(user) { user }) }
    assert_equal 5, open_to_all.payload(data.member).first[:data].size                       # (admin: false: whoever the app's if: lets in)
  end

  test "a list's widget searched as it opens: a value (equal), or an operator of the advanced search" do
    board = VueScaffold::Dashboard.new
    board.scaffold 'Admins', model: 'VueScaffold::User', search: { admin: true, login: { operator: 'contains', value1: 'ad' } }
    board.scaffold 'Users', model: 'VueScaffold::User', id: 'users'
    admins, users = board.payload(data.admin)
    assert_equal({ columns: { 'admin' => { 'operator' => 'eq', 'value1' => 'true' }, 'login' => { 'operator' => 'contains', 'value1' => 'ad' } } }, admins[:search])
    assert_nil users[:search]
  end

  test "a list's widget searched for the one viewing: search: ->(user) { ... }, called for each" do
    board = VueScaffold::Dashboard.new
    board.scaffold 'Mine', model: 'VueScaffold::User', search: ->(user) { { login: user.login } }
    assert_equal({ columns: { 'login' => { 'operator' => 'eq', 'value1' => 'admin' } } }, board.payload(data.admin).first[:search])
    assert_equal({ columns: { 'login' => { 'operator' => 'eq', 'value1' => 'member' } } }, board.payload(data.member).first[:search])
  end

  test 'an unknown area is a configuration error' do
    error = assert_raises(ArgumentError) { VueScaffold::Dashboard.new.text('Oops', area: :top) { '' } }
    assert_match(/left, main, right/, error.message)
  end

  test 'others see only what is meant for them; admin-only data is never computed for them' do
    grant_site('dashboard')
    sign_in(data.member)
    assert_equal %w[broken recent_activity members_only sizes], widgets.map { |w| w['id'] } # no admin widget, no settings list
    assert_empty @calls
  end

  test 'a failing widget shows its error, the others still load' do
    sign_in(data.admin)
    broken = widgets.find { |w| w['id'] == 'broken' }
    assert_match(/no such file/, broken['error'])
    assert_nil broken['data']
  end

  test 'one widget can be fetched alone (refresh)' do
    sign_in(data.admin)
    result = scaffold(:get, '/en', { widget: 'version' }).body['_dashboard_']
    assert_equal 'version', result['widget']
    assert_equal [ 'version' ], result['widgets'].map { |w| w['id'] }
  end

  test 'signed in with no dashboard: their profile opened instead (never on a widget refresh); with it, no profile' do
    sign_in(data.member)
    root = scaffold(:get, '/en').body
    assert_empty root['_dashboard_']['widgets']
    assert_equal VueScaffold::User.vs_collection_path('profile', locale: :en), root['_open_']
    assert_nil scaffold(:get, '/en', { widget: 'sizes' }).body['_open_']
    grant_site('dashboard')
    assert_nil scaffold(:get, '/en').body['_open_']
  end

  test "the navbar's Sign in (the profile, login=1): a visitor gets the login dialog; once signed in, the page they're on again" do
    assert_equal 401, visit(:get, '/en/users/profile', { login: '1' }).status
    sign_in(data.member)
    assert_equal true, scaffold(:get, '/en/users/profile', { login: '1' }).body['_reload_']
    assert scaffold(:get, '/en/users/profile').body['_dialog_']                    # (the profile itself, from the user menu)
  end

  test "visitors: nothing without the Anonymous group's dashboard permission; with it, what is meant for them" do
    VueScaffold::Group.ensure_anonymous!
    assert_empty visit(:get, '/en').body['_dashboard_']['widgets']
    assert_equal 403, visit(:get, '/en', { stat: '1' }).status
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'dashboard', enabled: true)
    assert_equal %w[broken sizes], visit(:get, '/en').body['_dashboard_']['widgets'].map { |w| w['id'] } # (nothing audited they may read: no recent activity)
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'read', item_type: 'Project', enabled: true, permissible_self: true)
    list = visit(:get, '/en').body['_dashboard_']['widgets']
    assert_equal %w[broken recent_activity sizes], list.map { |w| w['id'] }   # no admin widget, no settings list, no member-only one (audits: those of what they may read)
    assert_match(/NoMethodError/, list.last['error'])                       # (a block that assumes a user: its widget shows the error)
    assert_empty @calls
  end


  test "a widget whose if: raises (written for users, given a visitor's nil) is left out; errors name their class only to non-admins" do
    VueScaffold::Group.ensure_anonymous!
    VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'dashboard', enabled: true)
    VueScaffold.config.dashboard { |d| d.text('Mine', if: ->(user) { user.login.present? }) { 'x' }; d.text('Broken') { raise 'SELECT secret FROM t' } }
    list = visit(:get, '/en').body['_dashboard_']['widgets']
    assert_equal %w[broken], list.map { |w| w['id'] }
    assert_equal 'RuntimeError', list.first['error']                          # (not the message: it may hold SQL)
  end

end
