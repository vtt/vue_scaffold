# Reference

Configuration, platform models, rake tasks, testing your app and troubleshooting. Back to the [README](../README.md).

## Configuration reference

```ruby
VueScaffold.configure do |config|
  config.layout = 'scaffold'                    # layout of the page shell (default 'application')
  config.select_limit = 100                     # a form's select of records: at most this many sent, the rest searched on the server
  config.list_count_limit = 10_000              # a list's "1-25 of N": counted no further than this past the page ("of 10,025+"); nil: always exactly
  config.csv_download_limit = 100_000           # a list's Download CSV (list: { csv: true }): at most this many rows (the file named ...-first-100000.csv); nil: all
  config.csv_upload_limit = 10_000              # a list's Upload CSV (list: { csv_upload: }): at most this many rows a file (one transaction)
  config.csv_upload_size = 10 * 1024 * 1024     # ... and at most this many bytes
  config.export_queue_adapter = :async          # where exports from a screen run (ExportJob); nil: the app's job adapter
  config.favicon = '/icon.png'                  # the site's icon (a path here or an http(s) address); the site_icon setting overrides it; nil: none
  config.logo = '/logo.svg'                     # the site's logo (sign-in screens, navbar); the site_logo setting overrides it; nil: none
  config.parent_controller = 'ApplicationController'
  config.parent_mailer = 'ActionMailer::Base'
  config.cache = MyCache                        # responds to fetch(*keys) { } and clear (default: in-process)
  config.cache_version = -> { MyTranslations.timestamp }  # rebuild cached configs when it changes
  config.logger = Rails.logger
  config.ip2location = ->(ip) { 'City, Region (CC)' }      # nil when unknown (see IP locations)
  config.sso = VueScaffold::SSO::OpenIDConnect.new(issuer: '...', client_id: '...', client_secret: '...') # see Single sign-on; or several: { key => provider }
  # or, unset: each server's own providers from config/sso.yml (config.sso_file); see Single sign-on
  config.sso_email_claim = 'email'              # the claim holding the account's email (or a list, first present)
  config.sso_link_email = nil                   # a users column to link accounts by email (:email): none by default
  config.sso_accept_unverified_email = false    # take an email without email_verified (single-tenant issuers only)
  config.sso_signup = false                     # create users, linked, for accounts linked to nobody
  config.sso_user = ->(claims, request) { }     # your own rule: the user to sign in, or nil
  config.mount_path = '/admin'                  # where the gem's screens live (see Mount path; set outside to_prepare)
  config.cable_path = '/admin/ws'               # where the client's WebSocket connects (default: <mount path>/ws)
  config.allowed_origins = [ 'https://admin.example.com' ] # extra origins allowed to POST/PUT/DELETE
  config.sync_menus = true                      # create/restore declared menus at boot
  config.sync_helps = true                      # load the help pages (the gem's and config/helps) at boot (see Help pages)
  config.help_paths = nil                       # your help page directories (nil: config/helps)
  config.permissions = %w[archive publish]      # your own permission names, offered on the Permissions screen
  config.themes = %w[blue gold graphite forest burgundy dark clean] # color themes users choose from (the default; see Color themes)
  config.alias_user = 'User'                    # User as a name for VueScaffold::User (see Integrating an app with existing users)
  config.aliases = { 'Group' => :group, 'Audit' => :audit } # the same for any of the gem's models (names the app picks)
  config.status_report = ->(controller, format) { 'OK' }   # GET /admin?stat: a status text for monitoring
  config.audits_minimum_retention_months = 6    # the fewest months of audit trail kept: the audits_retention_months setting can't go lower
  config.replication_role = 'vs_peer'           # the role replication peers log in as: the same on every node; apps sharing a PostgreSQL server each their own
  config.alerts.to = -> { %w[ops@example.org] } # the app's own alerts (optional; see alerts.md): recipients, kinds, checks
  config.alerts.kind :disk, level: :critical, scope: :node
  config.alerts.check(:disk, every: 5.minutes, scope: :node) { |now| { 'disk:/var' => '95% full' } }
  config.dashboard { |d| ... }                  # see Dashboard
end
```

**Model class methods you can define:**

| Method | Purpose |
| --- | --- |
| `vs_config` | the configuration hash |
| `vs_path` | the model's URL path (default `model_name.collection`, e.g. `billing/invoices`) |
| `vs_http_actions` | actions served over HTTP only (JSON requests: uploads, ...) |
| `vs_download_actions` | HTTP-only actions a browser opens as a link (file downloads): the only ones answered to a request that isn't JSON |
| `vs_visitor_hidden_columns` | columns visitors never see (default `created_by`, `updated_by`) |
| `vs_list_scope(nesting:, params:, user: nil)` | base query for the list, before authorization (`user:` optional: the person listing) |
| `vs_tree_roots(nesting:, params:, user:)` | for a tree (`parent_id`), as `vs_list_scope`: top rows only (no parent, or one the person may not read), every row when searching or nested |
| `vs_live_parents?` | `false` to stop `related` signals to parents |
| `vs_untracked_columns` | an audited model's bookkeeping columns a job writes over and over (a sync's `synced_at`): a save changing only these writes them, but makes no audit entry and leaves `updated_at` alone; with another change, the entry leaves them out (default none) |
| `vs_audit_item_types` | an audited model whose rows change class (one table, a class per kind): every class name its rows may have been recorded as (default: its own name), so a record's **Audits** stay whole without an entry being rewritten (see [Audit trail](audit.md#audit-trail-and-recycle-bin)) |
| `recycle_recover_detached` | model names whose entries a recovery of this model leaves out (in their own bin): the gem's users, their memberships |
| `vs_search_<column>(query, condition, user:)` | the advanced search of that column, in Ruby, in place of its `search_sql`: the query narrowed by the condition (`operator`, `value1`, `value2`) for the person searching (see [Searching in Ruby](screens.md#searching-in-ruby-vs_search_column)) |
| `vs_select_search(query, text)`, `vs_select_search_columns`, `vs_select_order` | a form's select of this model's records past `config.select_limit`: what its search finds and in what order (see [`belongs_to`](screens.md#belongs_to-a-select-in-forms-a-link-in-lists)) |
| `<action>_authorized_for?(user, record = nil, options = {})` | authorization per action |
| `to_label(user)` | `[[id, label], ...]` for a polymorphic select of this model (see [Polymorphic associations](screens.md#polymorphic-associations)) |

**Instance methods:**

- `to_label`: the record's display name. Define it on every scaffolded model.

### Settings (the Configurations screen)

Policy settings are stored in `admin.configurations` and edited on the
**Configurations** screen. Each has a category: `boolean`, `integer`, `float`,
`string` or `json`. The value is stored as a string, checked against the
category when saved, and kept in a standard form ("yes" is saved as `true`,
JSON pretty-printed). The edit form shows the input for the category: a
checkbox, a number field, or text for strings and JSON. It switches as soon
as the category is changed.

The gem's own settings (the ones in the table below) are site admins'
only, to read and to change: other users who may read, edit or export
Configurations don't get those rows, their audit trail, notes or deleted
history. They're required, so nobody deletes or renames them, site admins
included: the screen offers no Delete for them, and code that tries
(`destroy`, `delete`) gets `false` and an error saying why. An app's own
settings follow the permissions like any model.

The gem creates its own settings with their
category, default and description on the first request, and describes any of
them that have no description. It never changes a value someone set. Call
`VueScaffold::Models::Configuration.seed!` in `db/seeds.rb` to have them in a
fresh database straight away. Settings the browser uses (`panel_popout`,
`session_reset_password_enabled`, `site_theme`, `site_title`, `site_icon`, `site_logo`) come with the page and are
pushed to open pages when they change. No other setting is sent to the
browser.

Read settings in code with the helper for their category:

```ruby
VueScaffold::Configuration.boolean('panel_popout', true)      # true / false
VueScaffold::Configuration.int('session_timeout', 120)        # Integer
VueScaffold::Configuration['site_email']                      # String
VueScaffold::Configuration.find_by(name: 'session_timeout').typed_value
```

| Setting | Meaning |
| --- | --- |
| `session_timeout` | idle minutes before logout (activity is recorded at most every minute, or a tenth of this when shorter, so an idle session may end up to that much early) |
| `session_expiry` | maximum session age |
| `session_lockout_attempts`, `session_lockout_expiry` | failed logins before a lockout, and its duration |
| `session_password_minimum_length` | the fewest characters a new password has (5-72, default 8) |
| `session_password_complexity` | what a new password holds besides its length: `0` nothing more, `1` letters and digits (default), `2` upper and lower case letters and digits, `3` those and a symbol; immutable users' passwords follow none (see [Authentication](authentication.md#authentication)) |
| `session_mfa_required` | who must sign in with a one-time password too, set up at their next sign-in: `0` nobody (default), `1` site admins, `2` also group managers and group admins, `3` every user; immutable users never |
| `session_reset_password_enabled` | `true` (default): users may reset a forgotten password by email; `false`: the login dialog offers no reset and reset requests are refused (e.g. a site signing in by single sign-on only), except a password change an administrator required, set with the token signing in gave |
| `session_reset_password_expiry` | how long a reset link is valid |
| `site_title` | the site's name: the Vue client's browser tab (open pages follow a change at once), the sign-in pages, and the security emails' sender name and subjects ("[Title] ..."); empty (default): the app's name (`VueScaffold.site_title`) |
| `site_icon` | the site's icon, for the browser tab and the home screen: a path on this site (`/icon.png`) or an http(s) address; anything else is refused. Empty (default): `config.favicon`. The sign-in pages show it, the app's layout shows it with `<%= vs_favicon_tags %>`, and open Vue pages switch to a new one at once (`VueScaffold.site_icon`). The gem only holds the address: it neither stores, checks nor resizes the image. Best: an SVG, or a square PNG of 180×180 (browsers show it at 16–32 px in the tab, up to 180 px on a phone's home screen) |
| `site_logo` | the site's logo: on the sign-in screens (the client's dialog and the sign-in pages, in place of the lock) and at the left of the navbar, leading to the dashboard. The same addresses as `site_icon`. Empty (default): `config.logo`; with neither, the lock and no logo in the navbar. Open Vue pages follow a change at once (`VueScaffold.site_logo`). Like the icon, the image is never stored or resized: browsers scale it down, never crop it, to at most 220×64 px on the sign-in screens and about 10×1.6 rem in the navbar. It loads in full with every sign-in screen and page, so keep it light. Best: an SVG, or a PNG of about 440×128 (twice the size, for sharp phone screens) and under 100 KB |
| `site_host` | the host in emails' links; notifications come from `noreply@` it (its domain needs SPF and DKIM) |
| `site_email` | the site admin's address: replies to notifications go there (`VueScaffold.site_admin_email`; `VueScaffold.noreply_email` is the sender) |
| `panel_popout` | `true` (default): nested lists and forms open in pop-out windows (filling the screen on phones and tablets); `false`: in their row (see The Vue client) |
| `site_theme` | `blue` (default), `gold`, `graphite`, `forest`, `burgundy`, `dark`, `clean`, or a theme your app adds: the color theme for everyone who hasn't chosen their own (see Color themes) |
| `audits_retention_months` | months of audit trail kept: `0` = unlimited (the default: the whole trail is kept); otherwise a month is removed whole once its last day is that many months past, its deletions gone from the recycle bin. Never lower than `config.audits_minimum_retention_months` (6): a lower value is refused, and the floor applies if raised later (see Partitioned by month) |
| `serialization_chunk_limit` | the largest part of an export file, in MB (128): one record with its files must fit. Exports refuse a bigger record, naming it; imports refuse a longer part. An import uses 4-5 times this in memory while it reads a part |
| `serialization_encryption_key` | the key every export is encrypted with, at least 32 characters (a random one is made at startup when empty; exports and imports are refused while it's shorter); an import needs the key the file was exported with (see Export and import) |

---

## Platform models reference

All are the gem's own classes (`VueScaffold::<Name>`), with their tables in
the schema `admin`; the behaviour is in the matching `VueScaffold::Models::*`
module.

| Model | What it holds |
| --- | --- |
| `VueScaffold::User` | login, name, email, password, `admin`, `enabled`, `immutable` (a service account only site admins see and change; see [Authentication](authentication.md#authentication)), `force_password_change`, tokens |
| `VueScaffold::Group` | a tree of groups (`parent_id`) |
| `VueScaffold::Identity` | a single sign-on account linked to a user (`issuer`, `subject`): one per provider per user, one user per account |
| `VueScaffold::Membership` | user ↔ group, `role` (0 member, 1 manager, 2 admin) |
| `VueScaffold::Permission` | group grants (see Authorization) |
| `VueScaffold::Session` | logins: IP address, user agent, last activity |
| `VueScaffold::Audit` | the audit trail and recycle bin |
| `VueScaffold::Comment` | comments on any record |
| `VueScaffold::Configuration` | settings (`VueScaffold::Configuration['name', default]`) |
| `VueScaffold::Language`, `VueScaffold::Translation` | database translations |
| `VueScaffold::Menu` | navigation |
| `VueScaffold::Help` | in-app help pages (a tree, shown from the Help button to holders of the `help` permission; see Help pages) |

`VueScaffold::NON_PERMISSIBLES` (`User`, `Group`, `Membership`, `Permission`,
`Session`, `Audit` and `Comment`, all `VueScaffold::`) use built-in rules instead of permission
records:

- group managers and admins can see users, create them, edit and delete
  users in no group, edit the users of their groups, recover deleted users
  (back in no group) and manage their groups' memberships; group admins
  also manage subgroups and their permissions; site admins and immutable
  users are left out (site admins only), and only site admins expunge
  users;
- immutable users have no access to users, groups, memberships,
  permissions or sessions (their own user record included); audits and
  comments follow what they can read, as for anyone;
- members see the active users of their own groups;
- sessions follow the users: everyone sees and logs out their own; others'
  show to whoever reads their users, and are logged out by whoever may edit
  them; visitors' sessions are site admins'; while simulating a user, the
  simulated user's (the browser's own session is the admin's);
- audits and comments follow what the user can read.

### Help pages

The gem ships help pages on using its screens (lists, forms, nested
screens, context menus, comments, your profile) and on administering the
system (users, groups, permission grants, sessions, configurations, audits,
menus, translations, help pages, replication), in English and Vietnamese.
They are files, loaded into the Help table at every boot (as the declared
menus are) and by `bin/rails vue_scaffold:helps`:

- a page missing from the table is created;
- a page as it was last loaded (nobody edited it since) takes the file's newer text;
- a page edited in the app is left as edited (`FORCE=1` replaces it);
- a page someone made by hand under the same name is never touched.

A page is a file per language, `<dir>/<locale>/<name>.html`: English is the
page; another language's file (title and content) becomes one of its
translations (`VueScaffold::HelpTranslation`, the page's nested
Translations, for a language the app has), shown to users of that
language, English where there is none. Each translation is loaded by the
same rules as its page, on its own: an edited one is kept while the page's
English still follows its file. Whoever may edit the page (a grant on it with
descendants) edits its translations. The English file starts with front
matter:

```html
---
title: Projects
parent: vs.using          # another page's name; none: the top level
order: 90
icon: fa-folder
access: signed_in         # granted (only who is granted it), signed_in or everyone
target: Project           # about a screen: shown only to who may open it, as its menu
hide_empty: true          # a section: not listed when none of its pages show to the user
---
<p>The projects screen lists ... See <a href="#help:vs.search">Searching</a>.</p>
```

`<a href="#help:name">` opens another page in the pane. The pane's start
page is the one named `home` (the gem's welcome, unless yours replaces it).
Your own pages go in `config/helps` (or `config.help_paths`): a page with the
same name as one of the gem's replaces it; the gem's pages are named `vs.*`,
so name yours otherwise (e.g. `app.projects`), and give them a gem section
as parent (`vs.using`, `vs.admin`) or one of your own. Pages need the
site-wide `help` permission to show at all.

---

## Rake tasks

| Task | Purpose |
| --- | --- |
| `bin/rails db:migrate` | runs the gem's migration with yours |
| `bin/rails generate vue_scaffold:install` | sets an app up (see [Installation](../README.md#installation)) |
| `bin/rails vue_scaffold:admin` | creates the first admin, the default language, the declared menus and the help pages |
| `bin/rails vue_scaffold:helps` | loads the help pages from their files (`FORCE=1`: replaces those edited in the app too) |
| `bin/rails vue_scaffold:delegation:check` | lists child group permissions that exceed their parent group |
| `bin/rails vue_scaffold:sessions:cleanup` | deletes expired sessions (what `VueScaffold::SessionsCleanupJob` does daily) |
| `bin/rails vue_scaffold:alerts:check` | runs the app alerts' round now and lists what's on (what the replicator, or `VueScaffold::AlertsJob` without replication, does every minute) |
| `bin/rails generate vue_scaffold:login_views` | copies the sign-in pages' views into the app to customize them (`--only style frame` for some) |
| `bin/rails vue_scaffold:files:prune` | removes files from the download cache written more than `attachment_cache_days` ago (`DAYS=` for another age; what `VueScaffold::AttachmentCacheCleanupJob` does daily) |
| `bin/rails vue_scaffold:audits:partitions` | creates the audit trail's partitions for this month and the next ones, removes the months past `audits_retention_months`, and lists them |

---

## Testing your app

**Load the code up front under CI.** In production Rails loads every class
at boot (eager loading), after the `to_prepare` blocks where the gem and the
app register their screens; in tests it loads them as they're used, so a
registry left empty at boot can pass every test. Turn eager loading on when
`CI` is set (GitHub Actions sets `CI=true`), and leave it off locally so a
single test starts quickly:

```ruby
# config/environments/test.rb
config.eager_load = ENV['CI'].present? # (CI: production's boot order, to_prepare before eager loading)
```

Screens run through the same dispatcher the WebSocket uses, so an
integration test can sign in over HTTP and then call screens directly, with
no browser. Paths are as the browser uses them, under the mount path
(`/en/admin/...` by default). Put this helper in
`test/support/scaffold_test_case.rb`:

```ruby
class ScaffoldTestCase < ActionDispatch::IntegrationTest
  Result = Struct.new(:status, :body)

  def sign_in(user, password)
    post '/en/admin/sessions', params: { login: user.login, password: password }, as: :json
    assert_response :ok
  end

  # One scaffold command, as the browser sends it over the socket.
  # _searching_, _sorting_, _pagination_ and _nesting_ are JSON-encoded like the client does.
  def scaffold(method, path, params = {})
    params = params.to_h { |k, v| [ k.to_s, k.to_s.match?(/\A_(searching|sorting|pagination|nesting|refresh)_\z/) && !v.is_a?(String) ? v.to_json : v ] }
    session = VueScaffold::Cable.session_record(cookies[VueScaffold::Cable.session_key])
    result = VueScaffold::Cable::Dispatcher.new(session_record: session, ip: '127.0.0.1', base_url: 'http://www.example.com', client: nil)
                                           .call(path: path, verb: method.to_s.upcase, params: params)
    Result.new(result.status, JSON.parse(result.json.to_json))
  end
end
```

(Require it from `test/test_helper.rb`, e.g.
`Dir[File.expand_path('support/**/*.rb', __dir__)].each { |f| require f }`.)

Then test what a user sees and may do:

```ruby
class ProjectsTest < ScaffoldTestCase
  setup do
    @alice = VueScaffold::User.create!(login: 'alice', name: 'Alice', email: 'alice@example.com', password: 'secret-password')
    @apollo = Project.create!(name: 'Apollo')
    group = VueScaffold::Group.create!(name: 'Apollo team')
    group.permissions.create!(name: 'read', item_type: 'Project', item_id: @apollo.id, permissible_self: true)
    VueScaffold::Membership.create!(group: group, user: @alice)
    Project.create!(name: 'Gemini')                 # Alice may not see this one
  end

  test 'alice lists only the projects she was given' do
    sign_in(@alice, 'secret-password')
    result = scaffold(:get, '/en/admin/projects')
    assert_equal 200, result.status
    assert_equal [ 'Apollo' ], result.body.dig('_scaffold_', 'items').map { |row| row['name']['value'] }
  end

  test 'searching' do
    sign_in(@alice, 'secret-password')
    result = scaffold(:get, '/en/admin/projects', { _searching_: { columns: {}, text: 'apo' } })
    assert_equal 1, result.body.dig('_scaffold_', 'pagination', 'total')
  end

  test 'the tasks of a project, nested' do
    sign_in(@alice, 'secret-password')
    result = scaffold(:get, '/en/admin/tasks', { _nesting_: { parent: 'Project', parent_id: @apollo.id, association: 'tasks' } })
    assert_equal 200, result.status
  end
end
```

Each list row is `{ 'id' => ..., '<column>' => { 'value' => ... } }`. A
create (`:post` to `/en/admin/projects`) answers 201, an update (`:put` to
`/en/admin/projects/<id>`) returns the saved row as `item`, and a failed validation
answers 406 with `errors` (column => messages). A signed-in user without the
permission gets 403 (the client shows "Not allowed"); 401 means nobody is
signed in (the client opens the login dialog, and the socket closes).

The origin check is off when
`config.action_controller.allow_forgery_protection` is false, which is the
default in the test environment. The menu sync doesn't run in tests.

---

### The gem's own tests

The gem is tested on its own, against `test/dummy`: a small app with
two models of its own (projects and their tasks) beside the gem's, mounted
at the root (`config.mount_path = '/'`, so its paths are `/en/projects`; the
mount path has tests of its own). The tests drop, create and migrate their
database (`vue_scaffold_test`) on every run, as CI does, and with `CI=1` they
load the code up front as production does (above):

```sh
cd vue_scaffold               # the gem's checkout
bundle install
DB_HOST=... DB_USERNAME=... DB_PASSWORD=... bin/test                 # everything
CI=1 DB_HOST=... bin/test                                           # as CI: the code loaded up front
DB_HOST=... bin/test test/integration/mixed_authorization_test.rb   # one file
```

They cover the gem's features through the dummy app: list, show, forms,
search, nested lists, batch and custom actions, notes and replies, the
recycle bin, export and import, the audit trail (visibility, partitions,
`__vs_data__`), authorization modes (the Anonymous group, private, mixed), custom
permissions, group roles and delegation, sign-in, password reset, one-time
passwords and single sign-on, the WebSocket channel and live updates, menus,
configurations, the install generator, and the README's examples, which they
run as written.

GitHub Actions (`.github/workflows/ci.yml`) runs them on every push to
`main` and every pull request, on Ruby 3.3 and 3.4 with PostgreSQL 18 (the
gem's minimum). The client's tests (below) run in a job of their own. A
failing test shows as an annotation on the run's summary page.

What every screen returns is kept as JSON snapshots in `test/snapshots`
(ids and times replaced by placeholders). After a change that is meant to
alter the output, record them again and review the diff:

```sh
SNAPSHOT_UPDATE=1 bin/test test/integration/scaffold_read_test.rb test/integration/scaffold_write_test.rb
```

The Vue client has tests of its own in `test/client`, run with
[Vitest](https://vitest.dev) in jsdom (no browser or Rails server needed):

```sh
npm install
npm test             # once
npm run test:watch   # again on every change
```

They cover the socket transport (`frontend/transport.js`: queuing until the
socket connects, the fallback to HTTP, the login dialog's 401, repeating GETs
after a dropped connection, live signals and watched models), the global
helpers, pop-out windows (opening size, following the content's height,
sizes set by hand), the context menu (confirmations, the preview before a
restore, uploads, dragging), form inputs (validation, password masking,
durations, the array list editor), the Columns and Sort menus, the login
dialog's password reset, and the app shell (color theme, client settings,
the status line and messages).
They import the components straight from `frontend/`, with the server played
by a fake ActionCable consumer or a stubbed axios adapter.

Tests of how an app uses the gem (its models, screens and data) belong in
the app.

---

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| A model has no menu entry | add `menu:` to `vs_config` and restart (or `VueScaffold::Menus.sync!`); it shows only to users who may list the model |
| A has-many count doesn't open a nested list | add `inverse_of` on both associations, and scaffold the child model |
| Everyone but admins sees an empty list | nobody has a `read` permission yet: create a group, grant it, add members |
| `scaffold :public is gone: grant the Anonymous group what visitors may do` | remove `:public`, and grant the [Anonymous group](authorization.md#visitors-the-anonymous-group) what visitors may do (`read`, `comment`, ...) |
| Visitors see nothing (or a menu without an entry) | the Anonymous group holds no grant for it: grant it, like any group |
| A `:private` model is only usable by admins | it defines no rules (`authorized_query` / `authorized_for?`): see [Your own authorization](authorization.md#your-own-authorization-scaffold-private) |
| The app won't start: `VueScaffold::ConfigError: Project.vs_config raised …` | a model's `vs_config` raises or doesn't return a Hash (checked at boot and on each reload in development): fix that method; the message names the model and the error |
| `VueScaffold::WriteRefused` (or a 403) from code that writes during a request | the user signed in may not make that write: grant the permission, move it into an `after_` callback (the system's), or wrap writes your app makes for itself in `VueScaffold.trusted_write` (see [Every write is checked](authorization.md#every-write-is-checked)) |
| "Exceeds what the parent group … holds" when app code grants a permission during a request | a group admin is signed in, and the grant is beyond their group's (the delegation cap): if your code has checked the user may have it given (an action's rule), grant it inside `VueScaffold.trusted_write` (see [Delegation](authorization.md#delegation)) |
| A form field's value is ignored when saved | the field isn't one of the form's columns for that action (create, update, batch), or the user may not write it |
| A `:private` model's recycle bin is empty for non-admins | define `self.recycle_scope(user, audits, permission)` |
| The page loads but shows "not logged in" | the WebSocket can't connect: check that the routes draw `vue_scaffold` (it mounts the socket at `config.cable_path`), the cable adapter, and `config.action_cable.allowed_request_origins` in production |
| POST/PUT/DELETE over HTTP answer 403 | the Origin check: the request didn't come from your site; add trusted origins to `config.allowed_origins` |
| Client changes don't show up | `config/vite.rb` must call `VueScaffold::Vite.configure` (it watches the gem's client); with a checkout, `bundle config local.vue_scaffold <its path>` |
| Vite: "VUE_SCAFFOLD_PATH is not set" | Vite was run without vite_ruby, or `config/vite.rb` is missing: `bin/vite build`, `bin/rails generate vue_scaffold:install` |
| Vite: "the app's node_modules lacks ..." | the client needs a package your app hasn't installed: run the install generator again (it adds the gem's `peerDependencies` to `package.json`), then `npm install` |
| Single sign-on says it failed | the server can't reach the issuer URL, the redirect URI registered with the provider differs from the one used, or the scope asks for something the provider doesn't offer; details in `config.logger` (debug) |
| Single sign-on says no account uses this login | no user is linked to that provider account: the user connects it from their profile (signed in with their password), or name a column in `sso_link_email` for existing users, or allow `sso_signup` |
| The app's tests fail with `relation "admin.users" does not exist` | the test database was built from `db/schema.rb`, which leaves out the `admin` schema: set `config.active_record.schema_format = :sql`, run `bin/rails db:schema:dump` and delete `db/schema.rb` |
| curl gets 404 at a scaffold URL, or 401 instead of the sign-in page | send `-H 'Accept: text/html'` as a browser does (the page shell and the redirect are for HTML requests); a POST also needs `-H 'Origin: https://your.site'` (else 403) |
| Labels show as `:activerecord.attributes...` | the key is missing in every locale: add it to a locale file or translate it on the Translations screen |
