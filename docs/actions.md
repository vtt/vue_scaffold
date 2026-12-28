# Actions, menus and the dashboard

Custom actions (with a worked example), actions that stay on HTTP, menus and the dashboard. Back to the [README](../README.md).

## Custom actions

Add context-menu entries in `vs_config` `actions:`, and implement them in a
`ScaffoldActions` module as `action_<name>`:

```ruby
class Project < ApplicationRecord
  def self.vs_config
    {
      actions: {
        archive: { type: :member, batch: true, confirm: true, permission: 'archive', label: 'Archive', icon: 'fa-archive' },
        report:  { type: :collection, permission: 'read', label: 'Report', icon: 'fa-chart-bar' },
        copy:    { type: :member, client: 'copy_name', label: 'Copy name', icon: 'fa-copy' }
      }
    }
  end

  module ScaffoldActions
    def action_archive
      if @record                                   # one row
        @record.update!(active: false)
      elsif params['_batch_'].is_a?(Array)         # marked rows: [{ 'id', 'label', 'lock_version' }]
        params['_batch_'].each do |mark|
          project = Project.find_by(id: mark['id'])
          project.update!(active: false) if project && @model.archive_authorized_for?(@user, project)
        end
      end
      @status = 'Archived'                         # status bar text
      @json['_refresh_'] = true                    # reload the list
      respond(@json, :ok)
    end

    def action_report
      @json['_message_'] = { label: 'Report', text: "#{Project.authorized_query(@user).count} projects" }
      respond(@json, :ok)
    end
  end
end
```

**Declaration keys:**

| Key | Meaning |
| --- | --- |
| `type` | `member` (a row), `collection` (the list's menu), `security` (the Security group; add `member: true` for a row action) |
| `permission` | the permission it needs, built-in or [your own](authorization.md#your-own-permissions): the action is offered when the user holds it, and enabled on the rows they hold it for |
| `batch: true` | also offered on marked rows; the action receives `params['_batch_']` with record id 0 |
| `confirm: true`, `confirm_text:` | ask first (a Symbol is translated) |
| `label`, `icon` (Font Awesome 5), `order` | how it looks |
| `hidden: true` | left out of the menu when disabled, instead of greyed out |
| `upload: true` / `upload_multiple: true` | pick file(s) and upload them (see [Actions that must stay on HTTP](#actions-that-must-stay-on-http)) |
| `client: 'name'` | run a JavaScript function in the browser instead (below) |
| `menu: false` | no menu entry: an action the app's own code calls (still declared, so it can be called, and still by its rule) |
| `url` | only to call something other than this model's action |

**Only declared actions can be called.** An `action_<name>` method is an
action only when `actions:` declares it (or `vs_http_actions` lists it);
any other method, a helper named that way included, answers 404.

**Who may run it.** With `permission:`, the permission decides: `permission:
'read'` opens it to whoever may read the row (or the list). For any other
rule, define `def self.<name>_authorized_for?(user, record = nil, options = {})`:
called without a record, it decides whether the action is offered at all;
with a record, whether it's enabled on that row. The handler checks it again
when the action runs, so a forged request is refused too. **An action with
neither is for site admins only**: nothing is implied, and only their menu
offers it.

There's no `url` or `method` to declare. The url is the model's row path or
list path plus the action name, and the WebSocket doesn't care about HTTP
verbs.

**Inside an action** you have `@model`, `@record` (`nil` for collection and
batch calls), `@user`, `params`, `@nesting_parent_record`, and the handler's
helpers. End with `respond(@json, status)`. Useful response keys:

| Key | Client effect |
| --- | --- |
| `@status = '...'` | status bar text |
| `@json['_refresh_'] = true` | reload the list (`'parent'`: reload the parent list) |
| `@json['_message_'] = { label:, text:, css_class: }` | message dialog (`text` may be HTML; `css_class` e.g. `'is-success'`) |
| `@json['_panel_'] = { ... }` | open a form panel (see `VueScaffold::Group#action_add_user` in the gem for a full example) |
| `@json['_unmark_'] = true` | clear the marked rows |

An action that opens a form uses the HTTP verb only for the form's own
buttons. A GET shows the form, and the submit button (`method: 'POST'`)
sends it back to the same action, which checks `@verb == 'POST'`.

### Client actions

`client: 'name'` runs entirely in the browser. Register the function when
mounting the client:

```js
mountVueScaffold({
  actions: {
    copy_name: ({ row }) => navigator.clipboard.writeText(row.name.value),
    open_map: ({ records }) => window.open('/map?ids=' + records.map((r) => r.id).join(',')),
    archive_now: async ({ http, url, row, refresh }) => { await http({ url: `${url}/${row.id}/archive` }); refresh() }
  }
})
```

The function receives `{ action, type, row, records, model, url, scaffold,
http, refresh }`; `url` is the list's path (mount path and locale included,
e.g. `/en/admin/projects`; never a query, even on a list a menu entry opened
searched). `confirm: true` asks first. A thrown error or rejected
promise is shown in a dialog. Anything that changes data must go through
`http` (the socket) so the server authorizes it.

---

## Example: posts, translations and a publish permission

A complete app: posts that writers create and edit, each with translations,
and a **Publish** action that only some people may run. Publishing a post is
a custom permission, `publish`. It reaches the translations too, because a
translation belongs to its post. The example is shown twice: with the gem's
groups and permissions (the default), and with the app's own rules
(`scaffold :private`).

**Tables**

```ruby
# db/migrate/xxxx_create_posts.rb
create_table :posts, id: :uuid do |t|
  t.string   :title, null: false
  t.text     :body
  t.uuid     :author_id
  t.datetime :published_at
  t.integer  :lock_version, null: false, default: 0
  t.timestamps
end

create_table :translated_posts, id: :uuid do |t|
  t.references :post, type: :uuid, null: false, foreign_key: true
  t.string   :locale, null: false
  t.string   :title, null: false
  t.text     :body
  t.datetime :published_at
  t.integer  :lock_version, null: false, default: 0
  t.timestamps
end
```

**Publishing** is the same for both models: a concern with the action.
`published_at` is not in the forms, so the only way to publish is the action.

```ruby
# app/models/concerns/publishing.rb
module Publishing
  extend ActiveSupport::Concern

  def published? = published_at.present?
  def publish! = update!(published_at: Time.current)

  # The Publish action of the context menu: one row, or the marked rows.
  module ScaffoldActions
    def action_publish
      records = @record ? [ @record ] : Array(params['_batch_']).filter_map { |mark| @model.find_by(id: mark['id']) }
      records = records.select { |record| @model.publish_authorized_for?(@user, record) } # each row checked again
      records.each(&:publish!)
      @status = "Published: #{records.size}"
      @json['_refresh_'] = true
      respond(@json, :ok)
    end
  end
end
```

### With the gem's permissions

The models only declare the action. `permission: 'publish'` is all it takes:
the action is offered to users who hold `publish` somewhere, enabled on the
rows they hold it for, and checked again when it runs (`publish_authorized_for?`
comes with the declaration). The permission also appears on the Permissions
screen.

```ruby
# app/models/post.rb
class Post < ApplicationRecord
  scaffold :auditing, :commenting
  include Publishing
  belongs_to :author, class_name: 'VueScaffold::User', optional: true
  has_many :translated_posts, inverse_of: :post

  before_validation(on: :create) { self.author ||= Thread.current[:current_user] }

  def to_label = title

  def self.vs_config
    {
      menu: { name: 'posts', label: 'Posts', icon: 'fa-newspaper', order: 100 },
      actions: { publish: { type: :member, batch: true, confirm: true, permission: 'publish', label: 'Publish', icon: 'fa-globe' } },
      list: { columns: [ :title, :author, :published_at, :translated_posts ] },
      create: { columns: [ :title, :body ] },
      show: { columns: [ :title, :body, :author, :published_at, :translated_posts ] }
    }
  end
end

# app/models/translated_post.rb
class TranslatedPost < ApplicationRecord
  scaffold :auditing
  include Publishing
  belongs_to :post, inverse_of: :translated_posts

  def to_label = "#{title} (#{locale})"

  def self.vs_config
    {
      actions: { publish: { type: :member, batch: true, confirm: true, permission: 'publish', label: 'Publish', icon: 'fa-globe' } },
      list: { columns: [ :locale, :title, :published_at ] },
      create: { columns: [ :post, :locale, :title, :body ] }
    }
  end
end
```

Who may do what is data: groups and their permissions (on the screens, or in
code as here). `permissible_descendants` carries a permission from a post to
the records that belong to it, its translations:

```ruby
# Writers: create, read and edit every post, and every translation (descendants).
writers = VueScaffold::Group.create!(name: 'Writers')
%w[create read update].each do |name|
  writers.permissions.create!(name: name, item_type: 'Post', permissible_self: true, permissible_descendants: true)
end

# Editors: read and publish every post, and every translation.
editors = VueScaffold::Group.create!(name: 'Editors')
%w[read publish].each do |name|
  editors.permissions.create!(name: name, item_type: 'Post', permissible_self: true, permissible_descendants: true)
end

# The launch post's translators: publish its translations, not the post itself.
translators = VueScaffold::Group.create!(name: 'Launch translators')
translators.permissions.create!(name: 'read', item_type: 'Post', item_id: launch.id, permissible_self: true, permissible_descendants: true)
translators.permissions.create!(name: 'publish', item_type: 'Post', item_id: launch.id, permissible_self: false, permissible_descendants: true)
```

The result:

| | Edit posts | Publish posts | Publish translations |
| --- | --- | --- | --- |
| Writers | all | no | no |
| Editors | no | all | all |
| Launch translators | no | no | the launch post's only |
| Site admins | all | all | all |

The same checks are available in code:
`post.authorized_for?(user, 'publish')`, `TranslatedPost.authorized_query(user, 'publish')`.

### With the app's own rules (`scaffold :private`)

Here the app decides by itself: authors handle their own posts, the users
listed in the `post_publishers` setting publish, and everyone signed in reads
what is published. A translation follows its post, which is how `publish`
reaches the translations: translating means editing the post, and publishing
a translation needs `publish` on its post. The tables, the concern and the
`vs_config` are the same as above.

```ruby
# app/models/post.rb
class Post < ApplicationRecord
  scaffold :private, :auditing, :commenting
  include Publishing
  belongs_to :author, class_name: 'VueScaffold::User', optional: true
  has_many :translated_posts, inverse_of: :post

  before_validation(on: :create) { self.author ||= Thread.current[:current_user] }

  # The app's own setting (Configurations): the logins of the publishers.
  def self.publisher?(user) = user.admin? || VueScaffold::Configuration.json('post_publishers', []).include?(user.login)

  # The posts user may act on with permission.
  def self.authorized_query(user, permission = 'read', options = {})
    return none unless user.is_a?(VueScaffold::User) && user.enabled
    return unscoped if publisher?(user)
    case permission.to_s
    when 'read' then unscoped.where(author_id: user.id).or(unscoped.where.not(published_at: nil))
    when 'create' then unscoped
    when 'update', 'delete', 'comment', 'recycle', 'recover' then unscoped.where(author_id: user.id)
    else none # 'publish': publishers only
    end
  end

  # Model level: signed-in users get the screens; Publish only publishers.
  def self.authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User) && user.enabled
    permission.to_s == 'publish' ? publisher?(user) : true
  end

  # Record level: one post (a new one: the model level decides).
  def authorized_for?(user, permission = 'read', options = {})
    return self.class.authorized_for?(user, permission, options) if new_record?
    self.class.authorized_query(user, permission).exists?(id: id)
  end

  # The recycle bin: authors their own deleted posts, publishers all of them.
  def self.recycle_scope(user, audits, permission = 'recycle')
    return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
    return audits if publisher?(user)
    audits.where("audits.data -> 'attributes' ->> 'author_id' = ?", user.id.to_s)
  end

  def to_label = title

  def self.vs_config
    {
      menu: { name: 'posts', label: 'Posts', icon: 'fa-newspaper', order: 100 },
      actions: { publish: { type: :member, batch: true, confirm: true, permission: 'publish', label: 'Publish', icon: 'fa-globe' } },
      list: { columns: [ :title, :author, :published_at, :translated_posts ] },
      create: { columns: [ :title, :body ] },
      show: { columns: [ :title, :body, :author, :published_at, :translated_posts ] }
    }
  end
end

# app/models/translated_post.rb
class TranslatedPost < ApplicationRecord
  scaffold :private, :auditing
  include Publishing
  belongs_to :post, inverse_of: :translated_posts

  # A translation follows its post: the same permission on the post, except
  # that adding or deleting a translation is editing the post.
  def self.post_permission(permission) = %w[create delete].include?(permission.to_s) ? 'update' : permission.to_s

  def self.authorized_query(user, permission = 'read', options = {})
    unscoped.where(post_id: Post.authorized_query(user, post_permission(permission)).select(:id))
  end

  def self.authorized_for?(user, permission = 'read', options = {})
    Post.authorized_for?(user, post_permission(permission), options)
  end

  def authorized_for?(user, permission = 'read', options = {})
    post.present? && post.authorized_for?(user, self.class.post_permission(permission), options)
  end

  def self.recycle_scope(user, audits, permission = 'recycle')
    posts = Post.authorized_query(user, 'update').select(Arel.sql('CAST(posts.id AS text)'))
    audits.where("audits.data -> 'attributes' ->> 'post_id' IN (#{posts.to_sql})")
  end

  def to_label = "#{title} (#{locale})"

  def self.vs_config
    {
      actions: { publish: { type: :member, batch: true, confirm: true, permission: 'publish', label: 'Publish', icon: 'fa-globe' } },
      list: { columns: [ :locale, :title, :published_at ] },
      create: { columns: [ :post, :locale, :title, :body ] }
    }
  end
end
```

The action is unchanged: `permission: 'publish'` makes the gem ask
`authorized_for?(user, 'publish')` of the model (offer the action) and of
each row (enable it, check it when it runs). Here those are the app's
answers instead of the gem's permissions.

| | Gem's permissions | `scaffold :private` |
| --- | --- | --- |
| Who may publish | data: groups granted `publish` | code: `Post.publisher?` |
| Translations | `permissible_descendants` on the post | `TranslatedPost` asks its post |
| Changing the rules | on the screens, no deploy | in code, deployed |
| Fits | rules that are about who belongs where | rules the app already has elsewhere |

---

## Actions that must stay on HTTP

File uploads, downloads and links in emails can't go over a WebSocket. List
such actions on the model, give each its rule, and route them in your app:

```ruby
class Project < ApplicationRecord
  def self.vs_http_actions = %w[import]          # JSON requests (the client's upload)
  def self.vs_download_actions = %w[brief]       # a link the browser opens (a file)

  def self.import_authorized_for?(user, record = nil, options = {}) = (record || Project).authorized_for?(user, 'update', options)
  def self.brief_authorized_for?(user, record = nil, options = {}) = (record || Project).authorized_for?(user, 'read', options)
end
```

```ruby
# config/routes.rb, in the vue_scaffold block
post 'projects/:id/import', to: 'projects#import'
get 'projects/:id/brief', to: 'projects#brief'
```

```ruby
# app/controllers/projects_controller.rb
class ProjectsController < ApplicationController
  include VueScaffold::Authentication   # session checks, login headers
  include VueScaffold::Controller       # prepares @model, @record, @config, @user, @json and authorizes

  def import
    file = params['files'][0]
    # ... read file.tempfile, change @record ...
    render json: @json.merge('_refresh_' => true), status: :ok
  end

  def brief = send_data(@record.brief, filename: 'brief.txt')
end
```

**JSON requests only, but declared downloads.** An action in a scaffold
controller answers JSON requests (`Accept: application/json`), as the Vue
client sends them, uploads included. Write your HTTP actions that way: take
JSON, answer JSON. The only exception is a download a browser opens (a
link, an emailed URL): list it in `vs_download_actions`. Any other request
(HTML, `*/*`, a forged `Accept` header) is answered **406** before the action
runs.

**Every request is authorized**, whatever its format, before the action
runs: the record (`@record`), its nesting and the action's rule
(`<name>_authorized_for?`), as over the socket. An HTTP action naming no rule
is for site admins only (as a custom action), and a routed action the model
doesn't declare (in `vs_http_actions` or `vs_download_actions`) answers 404.
So use `@record`, never `params[:id]` yourself.

This applies only to controllers that include `VueScaffold::Controller`.
Your app's own pages and controllers (plain MVC, with
`VueScaffold::Authentication` for sign-in or not) are untouched: they don't
go through the gem's checks, and their authorization is yours.

The socket answers these actions with 405, and the client automatically
repeats them over HTTP. Uploads are sent as POST with `files[]`.
`VueScaffold::Controller` finds the model from the controller's name
(`ProjectsController` → `Project`); declare it with `scaffold_model 'Project'`
when the names differ.

Paths for links (under the mount path): `Project.vs_collection_path('export')`
→ `/en/admin/projects/export`, `Project.vs_member_path('import', id: p.id)` →
`/en/admin/projects/<id>/import`.

---

## Menus

Menus are records in `admin.menus`, editable on the **Menus** screen. A link
is a model (`Project`), a model action (`VueScaffold::Configuration#clear_cache`) or a
URL. A menu entry is shown only to users who may list its model.

Models declare their menus in `vs_config`:

```ruby
menu: [
  { name: 'work', label: 'Work', icon: 'fa-briefcase', order: 100 },                 # a heading
  { name: 'work.projects', parent: 'work', label: 'Projects', icon: 'fa-folder', order: 10 },
  { name: 'work.report', parent: 'work', action: 'report', label: 'Report' },         # a collection action
  { name: 'work.mine', parent: 'work', label: 'My projects', order: 5, search: { mine: 'yes' } } # the list, searched
]
```

**A searched entry** (`search:`) opens the model's list already searched,
in the same shape as a dashboard widget's (`d.scaffold`): `{ column =>
value }` (equal) or `{ column => { operator:, value1:, value2: } }` (the
advanced search's operators), each a search column of the list (one the
model searches itself, `vs_search_mine`, too). It's kept in the entry's
link, after `?`: `Project?mine=yes`, or
`Project?budget[operator]=gt&budget[value1]=5`; admins type it there on the
Menus screen too (a model's list only: not an action or a URL). The person
sees the search in the search panel and can reset it. Equal is `eq`, or
`equals` for a select or checkbox column (its search form offers Equals and
Not equals only): `eq` or no operator there becomes `equals`, so the panel
shows it (the same for `search: { defaults: }`). The entry's URL
carries the search (`?_searching_=...`), so it's a page of its own: two
entries for one model, one searched (Projects and My projects), never share
a window, and reload and history keep it.

When the app boots, every declared menu that is missing is created. Existing
declared menus get their parent and their link (its search with it)
restored; labels, order,
icons and everything else stay as admins edited them. Menus created by hand
are never touched. A menu whose parent doesn't exist yet goes to the top
level and moves under its parent at a later boot.

A menu's `link` names a model (`'Email::Domain'`), a model's collection
action (`'VueScaffold::Configuration#clear_cache'`), `'vue_scaffold_root_path'`
for the dashboard (under the mount path, so a Home entry follows
`config.mount_path`), or a literal URL such as `'/'` (the app's own pages).

Other attributes: `i18n` (translated label), `display` (0, the default:
open the screen; 2: open the link in a new browser tab), `history`, `access`
(0 granted groups only, 1 signed-in users, 2 everyone; not for a model's
entry), `role`, `link_confirm`, `link_method`, `enabled`. An entry for a model
shows to whoever may list it; see
[Who sees menus and help pages](authorization.md#who-sees-menus-and-help-pages).

The boot sync is skipped in rake tasks and tests; seeds should call
`VueScaffold::Menus.sync!`. Turn it off with `config.sync_menus = false`.

---

## Dashboard

The gem's root, its mount path (`/admin` by default), shows widgets you
declare in the initializer, to users holding the site-wide `dashboard`
permission (site admins always; see [Your own permissions](authorization.md#your-own-permissions)).
Granted to the [Anonymous group](authorization.md#visitors-the-anonymous-group),
it shows to visitors too: blocks and `if:` lambdas then receive `nil` for the
user, so write them for that (`user&.login`), or keep a widget from visitors
with `if: ->(user) { user }` or `admin: true`. The status report follows the
same permission.

```ruby
VueScaffold.configure do |config|
  config.dashboard do |d|
    d.values('Version', area: :left, admin: true) { |user| { 'Release' => '1.2', 'Ruby' => RUBY_VERSION } }
    d.table('Database', area: :right, admin: true, columns: %w[Table Size]) { |user| [ [ 'users', '1 MB' ] ] }
    d.text('Disk usage', refresh: 300) { |user| `df -h /` }
    d.html('Notice') { |user| '<b>Maintenance tonight</b>' }
    d.frame 'Report', url: '/report.html'
    d.scaffold 'Recent activity', model: 'VueScaffold::Audit'
    d.scaffold 'To moderate', model: 'Post', search: { status: 4 }
    d.component('Weather', 'my-weather') { |user| { city: 'Vancouver' } }
  end
end
```

| Widget | Shows |
| --- | --- |
| `values` | label/value pairs from a hash |
| `table` | rows (arrays, or hashes keyed by column) under `columns:`; none: `empty:` (a text of your own), else "Nothing"; every other row shaded, as the lists are (`striped: false`: none); `align: { 'Size' => :right }` aligns a column (`left`, `center`, `right`; right: digits the same width) |
| `text` | preformatted text |
| `html` | trusted HTML |
| `frame` | a page in an iframe |
| `scaffold` | a model's list, with its context menu; shown only to users who may list the model, the rows they may see. `search:` opens it searched (the user can reset it): `{ column => value }` (equal) or `{ column => { operator:, value1:, value2: } }` (the advanced search's operators), each a search column of its list; or `->(user) { ... }` returning that hash, for the one viewing (`search: ->(user) { { mine: 'yes' } }`, with a [search in Ruby](screens.md#searching-in-ruby-vs_search_column)) |
| `component` | your own Vue component, registered with `setup(app)` (see [The Vue client](client.md#the-vue-client)); it receives `data` and `widget` props |

**Options:**

- `area`: `:left`, `:main` (the default) or `:right`. A side panel appears
  only when it holds a widget the user can see.
- `order`.
- `refresh`: seconds between reloads of that widget.
- `admin: true`: admins only.
- `if: ->(user) { ... }`: show the widget only to some users.
- `max_height`: a widget's greatest height, in any column (it is never
  taller than its content: not a fixed height), a CSS length: `'50%'` of its
  column's height, `'200px'`, `'20em'`, `'40vh'`, or `'none'` for no limit.
  Unset: `'25%'` on a desktop, 60% of the screen on a phone. A longer one
  scrolls inside; a column scrolls past the screen. A widget alone in its
  column fills it, whatever its `max_height`. On a desktop, a column's last
  widget fills what the others leave, down to the screen's bottom; a longer
  one shows all of it, past the bottom (the column scrolls), unless given a
  `max_height`.
- `id`: the default is the parameterized title (a title with a hyphen,
  "Sign-ins", keeps it: give `id:` when a test or a refresh names it).

**Ready-made widgets** over the gem's own data, one line each. Site admins
only unless given `admin: false`; a title of your own as the first argument;
any option above:

```ruby
config.dashboard do |d|
  d.alerts                         # the app's own alerts on (config.alerts: see alerts.md), the most serious first
  d.replication                    # this node and its state, the setup (a single node, or the peers and how far behind each is), open alerts
  d.failed_jobs                    # replicated jobs that failed (kept with the log, at least 3 days), with their errors
  d.failed_jobs extra: ->(user) { [ [ time, 'MyJob', 'dead', 'error' ] ] } # ...and your job queue's, merged by time
  d.sign_ins area: :right          # signed in today, sessions, locked out, wrong passwords pending, disabled
  d.database limit: 15             # the database's size, its largest tables (a partitioned one counted whole), the rest in one "+N more tables" line; limit: :none (or 0) every table
  d.top_queries queries: 15        # where the database's time goes: the statements by total time, all of them first (pg_stat_statements)
end
```

| Widget | Id | Refresh |
| --- | --- | --- |
| `alerts` (`limit:`, 10) | `alerts` | 60 s |
| `replication` | `replication` | 60 s |
| `failed_jobs` (`limit:`, 10) | `failed_jobs` | 120 s |
| `sign_ins` | `sign_ins` | 300 s |
| `database` (`limit:`, 25; `:none` or 0: all) | `database` | 600 s |
| `top_queries` (`queries:`, 10) | `top_queries` | 300 s |

`top_queries` needs PostgreSQL's `pg_stat_statements`: in
`shared_preload_libraries` (a restart) and `CREATE EXTENSION
pg_stat_statements` in the app's database; until then the widget says which
is missing. Each row: calls, total and mean time, rows, the statement (values
as `$1`, never the data); the counts since the last restart or
`pg_stat_statements_reset()`, each node its own.

Their labels come from the locale (`dashboard.*`), English by default.

Blocks run only for users who see the widget. A block that raises shows its
error inside its own widget, and the other widgets still load. On a desktop,
a widget is at most a quarter of its column's height, or its `max_height:`
(a long one scrolls inside; a widget alone in its column fills it; a
column's last widget fills the rest of it, or shows all of it: the column scrolls). On phones the widgets stack.
