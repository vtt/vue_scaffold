# VueScaffold

[![CI](https://github.com/vtt/vue_scaffold/actions/workflows/ci.yml/badge.svg)](https://github.com/vtt/vue_scaffold/actions/workflows/ci.yml)

Admin screens for a Rails app, driven by your models. You describe a model
once, which columns to list, search, show and edit, and VueScaffold gives you
a complete screen for it:

- **Lists:** paging, sorting, a text search and an advanced search per column,
  and nested lists of related records, for example a project's tasks. Each
  user can hide columns, reorder them and sort by several columns.
- **Forms:** create, edit and show forms built from your column types. Batch
  edit and batch delete work on the rows a user marks.
- **Authentication:** the gem's users and their sessions, password login
  with lockout, password reset by email, one-time passwords (TOTP), single
  sign-on with any OpenID Connect provider, and API tokens for an app's API.
- **Authorization:** groups, memberships and permissions, per model or per
  record, inherited down your `belongs_to` chains. Group managers manage
  memberships; group admins also delegate permissions to child groups.
- **Audit trail:** who changed what, from where, for every record, plus a
  **recycle bin** that recovers deleted records along with their children.
- **Comments** on records, a **dashboard**, **navigation menus**, in-app
  **help pages**, **translations** edited in the database, and **color
  themes**. All of it lives under one mount path (`/admin` by default),
  leaving the rest of the site to your app.
- **A Vue 3 client** that talks to the server over one WebSocket
  (ActionCable). A change one user makes appears at once in every other
  browser showing that data. It works on desktops and phones.

You write Ruby on the model. There are no controllers, views or JavaScript to
write for a standard screen.

---

## Contents

1. [How it works](#how-it-works)
2. [Requirements](#requirements)
3. [Installation](#installation)
4. [Your first screen](#your-first-screen)
5. [Model configuration (`vs_config`)](#model-configuration-vs_config)
6. [Column hooks: computed values and custom inputs](#column-hooks-computed-values-and-custom-inputs)
7. [Associations and nested lists](#associations-and-nested-lists)
8. [Authentication](#authentication)
9. [Single sign-on](#single-sign-on)
10. [Integrating an app with existing users](#integrating-an-app-with-existing-users)
11. [Authorization](#authorization)
12. [Audit trail and recycle bin](#audit-trail-and-recycle-bin)
13. [IP locations (IP2Location)](#ip-locations-ip2location)
14. [Comments](#comments)
15. [Export and import](#export-and-import)
16. [Custom actions](#custom-actions)
17. [Example: posts, translations and a publish permission](#example-posts-translations-and-a-publish-permission)
18. [Actions that must stay on HTTP](#actions-that-must-stay-on-http)
19. [Menus](#menus)
20. [Dashboard](#dashboard)
21. [Translations](#translations)
22. [Live updates](#live-updates)
23. [Accessibility](#accessibility)
24. [Color themes](#color-themes)
25. [The Vue client](#the-vue-client)
26. [Configuration reference](#configuration-reference)
27. [Platform models reference](#platform-models-reference)
28. [Rake tasks](#rake-tasks)
29. [Testing your app](#testing-your-app)
30. [Troubleshooting](#troubleshooting)
31. [License](#license)

---

## How it works

```
 Browser (Vue 3 client)                         Rails app
 ─────────────────────                          ─────────────────────────────────────
 /admin/projects ─ page load (HTTP) ────────▶  the page shell (vue_scaffold)
            ── WebSocket /admin/ws ──────────▶  VueScaffold::ScaffoldChannel
               { path: '/en/admin/projects',         │  resolves the path to a model
                 method: 'GET', params }             │  (VueScaffold::Paths)
                                                     ▼
                                                VueScaffold::Handler
                                                  ├─ Project.vs_config
                                                  ├─ Project.list_authorized_for?(user)
                                                  ├─ Project.authorized_query(user)
                                                  └─ column hooks, custom actions
            ◀── JSON (rows, config) ──────────
            ◀── live signals ─────────────────  after_commit: "Project changed"
```

- **Screens are addressed by model, not by routes.** Under the mount path
  (`/admin` by default), `Project` lives at `/admin/projects`, and a
  namespaced `Billing::Invoice` at `/admin/billing/invoices`. Records live at
  `/admin/projects/:id`. There is one catch-all route that serves the page shell;
  everything else travels over the socket.
- **The socket is the session.** A user logs in over HTTP, and the browser
  then opens the WebSocket with its session cookie. Every command re-checks
  the user, the session and the permissions, so logging out or losing a
  permission takes effect immediately.
- **Your models stay yours.** The gem's own models live in its namespace
  (`VueScaffold::User`, `VueScaffold::Group`, ...), so they never collide with
  the app's classes. The `scaffold` macro gives any model of yours a screen.

---

## Requirements

- Ruby 3.3+ (for `SecureRandom.uuid_v7`), Rails 8.1+
- PostgreSQL. The gem's tables live in the schema `admin`. Primary keys are
  time-ordered UUIDv7, which keep indexes compact as tables grow: `uuidv7()`
  on PostgreSQL 18+, and before 18 the gem's SQL function `admin.vs_uuidv7()`
  (created by the gem's migration). To give an app's own tables the same
  defaults: `ALTER TABLE ... ALTER COLUMN id SET DEFAULT admin.vs_uuidv7()`
  (only the default changes; existing ids stay). Because it is a function,
  build databases from migrations or `db/structure.sql`; `db/schema.rb` does
  not carry it.
- ActionCable: the `async` adapter in development, and a multi-process
  adapter (Redis, or Rails 8's Solid Cable) in production.
- A JavaScript build with Vite (`vite_rails`) and npm.
- Every scaffolded model needs a UUID or integer `id`. Models with an audit
  trail need nothing more: the gem adds its own column to their table (see
  [Audit trail](#audit-trail-and-recycle-bin)). An integer `lock_version`
  column is optional; with it, edits are protected against overwriting
  someone else's change.

---

## Installation

Adding the gem to an app that already has users (a `users` table, Devise,
`has_secure_password`)? Install as below, then follow
[Integrating an app with existing users](#integrating-an-app-with-existing-users)
to move them into the gem's `admin.users`.

### Quick install

In a Rails app on PostgreSQL (a new one works:
`rails new myapp -d postgresql --skip-javascript`):

```ruby
# Gemfile: from wherever you keep the gem
gem 'vue_scaffold', git: '<repository URL>'   # or path: 'vendor/vue_scaffold', or a gem server
```

```sh
bundle install
bin/rails generate vue_scaffold:install   # models, initializer, routes, layout, client, Vite, npm install
bin/rails db:migrate                      # the platform tables (schema "admin")
bin/rails vue_scaffold:admin              # the first admin; prints its password
bin/rails server
```

Open `/admin` (the gem's mount path) and log in as `admin`. The dashboard and
the Security, Maintenance and Administrator menus are there. Next, give one of your models a screen:
see [Your first screen](#your-first-screen).

The generator is safe to run again: it skips what is already done, and it
never overwrites a file you changed; instead it tells you what to add.
**After upgrading the gem** (`bundle update vue_scaffold`), run it again:
an installed gem lives in a folder named after its version, and the
generator points `package.json` at the new one and runs `npm install`.
Options: `--skip-frontend` (no layout, entry point, package.json or Vite
changes) and `--skip-npm`. If `vite_rails` isn't set up yet, the generator
runs `vite install` first.

`vue_scaffold:admin` takes `LOGIN`, `EMAIL`, `NAME` and `PASSWORD` from the
environment (defaults: `admin`, `admin@example.com`, `Administrator`, and a
random password). It also creates the default language and the menus your
models declare.

### Manual installation (what the generator does)

Follow these steps to install by hand, or to see what the generator changed.

#### 1. Add the gem and the npm package

```ruby
# Gemfile
gem 'vue_scaffold', git: '<repository URL>'   # or path: 'vendor/vue_scaffold', or a gem server
```

The gem brings `vite_rails`, `activerecord-session_store`,
`activerecord-import`, `bcrypt`, `jwt` and `rotp` with it.

The client is the npm package at the gem's root, so npm installs it from
the folder Bundler put the gem in (`bundle info --path vue_scaffold` prints
it). Add it, and its peer dependencies, to your `package.json`:

```jsonc
{
  "dependencies": {
    "vue_scaffold": "file:/path/printed/by/bundle-info",   // a relative path when the gem is inside your app
    "vue": "^3.5.0",
    "axios": "^1.13.0",
    "@rails/actioncable": "^8.1.0",
    "bulma": "^0.9.4",
    "@fortawesome/fontawesome-free": "^5.15.4",
    "qrious": "^4.0.2"
    // plus "@tiptap/vue-3", "@tiptap/pm", "@tiptap/starter-kit" and the
    // @tiptap/extension-* packages listed in the gem's package.json
    // (the rich-text editor; MIT licensed)
  }
}
```

```sh
bundle install
npm install
```

#### 2. Create the tables

The gem's single migration is added to your app's migrations automatically:

```sh
bin/rails db:migrate
```

It creates, in the schema `admin`: `users`, `groups`, `memberships`,
`permissions`, `sessions`, `audits`, `comments`, `configurations`,
`languages`, `translations`, `menus` and `helps`. A database that already has
`admin.users` is left untouched.

#### 3. The platform models (nothing to add)

The gem brings its own models, in its namespace: `VueScaffold::User`,
`VueScaffold::Group`, `VueScaffold::Membership`, `VueScaffold::Permission`,
`VueScaffold::Session`, `VueScaffold::Audit`, `VueScaffold::Comment`,
`VueScaffold::Configuration`, `VueScaffold::Language`,
`VueScaffold::Translation`, `VueScaffold::Menu` and `VueScaffold::Help`. They
never collide with your app's own `User`, `Group`, `Comment` and so on, which
stay yours.

Their screens keep plain names under the mount path: `/admin/users`,
`/admin/groups`, translations under `activerecord.models.user`. Polymorphic
columns (audits, permissions, comments) store the full class name, e.g.
`VueScaffold::User`.

To add methods or associations, include a module from an initializer:

```ruby
# config/initializers/vue_scaffold.rb
Rails.application.config.to_prepare do
  VueScaffold::User.include(UserExtensions)   # app/models/concerns/user_extensions.rb
end
```

#### 4. Session store, base controller and WebSocket connection

Sessions are kept in the database (`admin.sessions`); the WebSocket
authenticates from them:

```ruby
# config/initializers/session_store.rb
Rails.application.config.session_store :active_record_store, key: '_myapp_session'
```

```ruby
# app/controllers/application_controller.rb
class ApplicationController < ActionController::Base
  include VueScaffold::RequestContext   # current user, locale, audit data per request
  include VueScaffold::OriginCheck      # CSRF protection by Origin header (replaces Rails' token check)
end
```

`VueScaffold::OriginCheck` lets POST, PUT and DELETE requests through only
from pages of this site (the browser's `Origin` or `Sec-Fetch-Site` header);
trust other origins with `config.allowed_origins`. A controller that takes
such requests from other programs (an API, a webhook) leaves the check out
with `skip_origin_check`, which takes the options of `skip_before_action`
(an API signed in with API tokens: see
[Authentication](#authentication)):

```ruby
class Api::V1::BaseController < ApplicationController
  skip_origin_check            # or: skip_origin_check only: :create
end
```

```ruby
# app/channels/application_cable/connection.rb
module ApplicationCable
  class Connection < ActionCable::Connection::Base
    include VueScaffold::Connection     # authenticates the socket from the session cookie
  end
end
```

#### 5. Routes

```ruby
# config/routes.rb
Rails.application.routes.draw do
  root 'pages#home'          # the site's root stays yours

  vue_scaffold do            # (/:locale)/admin/...: the locale, then the mount path
    # ... your own HTTP routes for your screens (uploads) go here ...
  end
end
```

`vue_scaffold` draws, under an optional locale and the mount path, the
dashboard, login/logout, SSO, password reset and downloads, then the routes
in the block, then the page shell for every scaffold URL. It also mounts
Action Cable for the client's WebSocket (see below). It has its own
locale scope, so call it outside the app's `scope '(:locale)'`. You do **not** add
a route per model: the shell covers every scaffolded model. Give the locales
another pattern with `vue_scaffold(locale: /en|de|fr/) do ... end`.

##### Mount path

The gem's screens live under `/admin` by default, after the locale:
`/en/admin/projects`, the dashboard at `/en/admin`, login at
`/en/admin/sessions`. The locale is optional: `/admin/projects` uses the
default locale (`I18n.default_locale`), and links leave it out for that
locale. Change it in an
initializer (routes read it when they're drawn, so not in `to_prepare`):

```ruby
# config/initializers/vue_scaffold.rb
VueScaffold.config.mount_path = '/backoffice' # or '/' for the site's root
```

The WebSocket follows it too: `vue_scaffold` mounts Action Cable at
`config.cable_path`, by default `<mount path>/ws` (`/admin/ws`), and the page
tells the client where to connect (a `vs-cable` meta tag). Set it on its own
with `VueScaffold.config.cable_path = '/admin/socket'`. If the app mounts
Action Cable itself, draw the block with `vue_scaffold(cable: false)` and
set `cable_path` to the app's path. Rails also mounts Action Cable at
`/cable` unless `config.action_cable.mount_path = nil`; set that when the
app has no other use for it.

Links, menus, emails and the client follow it. Paths outside it are never
the gem's, so the app's own pages and routes don't collide with model
paths. Single sign-on comes back to `<mount path>/sessions/authorize`:
register that redirect URI with the provider.

#### 6. Layout and JavaScript entry point

The layout is the HTML shell that boots the client:

```erb
<%# app/views/layouts/scaffold.html.erb %>
<!DOCTYPE html>
<html>
  <head>
    <title>My Admin</title>
    <meta name="viewport" content="initial-scale=1.0, maximum-scale=1.0, minimum-scale=1.0, user-scalable=no" />
    <meta charset="utf-8">
    <%= vue_scaffold_meta_tags %>
    <%= vite_client_tag %>
    <%= vite_javascript_tag 'scaffold' %>
  </head>
  <body><%= yield %></body>
</html>
```

```js
// app/frontend/entrypoints/scaffold.js
import { mountVueScaffold } from 'vue_scaffold'
import '../stylesheets/application.scss'   // optional: your own styles

mountVueScaffold()
```

In `vite.config` (or `vite.config.mts`), deduplicate the shared libraries
and keep the gem's link in `node_modules`:

```js
export default defineConfig({
  plugins: [ RubyPlugin(), vue() ],
  resolve: {
    dedupe: [ 'vue', 'axios', '@rails/actioncable' ],
    preserveSymlinks: true
  }
})
```

`package.json` links the gem's client (`file:`) from wherever the gem is,
usually outside your app. Without `preserveSymlinks`, Vite follows the link
and looks for the client's packages (Vue, Bulma, Font Awesome) next to the
gem, where there are none: "Can't find stylesheet to import".

If you work on the gem from a checkout (Gemfile `path: '../vue_scaffold'`,
package.json `file:../vue_scaffold`), add its folder to `config/vite.json`
so that Vite rebuilds when the client changes (paths are relative to the
project root; the install generator does this for a checkout):

```json
{ "all": { "watchAdditionalPaths": [ "../vue_scaffold/frontend/**/*", "../vue_scaffold/package.json" ] } }
```

Branding: set a background image in your stylesheet with
`:root { --vs-background-image: url('../images/logo.png'); }`. Each color
theme can have its own (see [Background image per theme](#background-image-per-theme)).

Give the layout's `<html>` the color theme, so the page has the right colors
before the client starts (see [Color themes](#color-themes)):
`<html data-vs-theme="<%= vue_scaffold_theme %>">`.

#### 7. Initializer

```ruby
# config/initializers/vue_scaffold.rb
Rails.application.config.to_prepare do
  VueScaffold.configure do |config|
    config.layout = 'scaffold'                          # the layout from step 6
    config.parent_mailer = 'ApplicationMailer'
    config.ip2location = ->(ip) { IpLocation.lookup(ip) } # optional: see IP locations
  end
end
```

`to_prepare` re-runs the block when code reloads in development, so lambdas
that reference your app's classes stay current. All options are listed in the
[Configuration reference](#configuration-reference).

#### 8. Create the first admin

```sh
bin/rails db:migrate
bin/rails vue_scaffold:admin    # or LOGIN=... EMAIL=... PASSWORD=... bin/rails vue_scaffold:admin
```

Start the server (`bin/dev` or `bin/rails server`), open `/admin`, and log in.
Admins (`user.admin = true`) can do everything; other users can do nothing
with your models until you grant them permissions (see
[Authorization](#authorization)).

---

## Your first screen

Take a plain Active Record model:

```ruby
# db/migrate/xxxx_create_projects.rb
create_table :projects, id: :uuid do |t|
  t.string  :name, null: false
  t.text    :description
  t.date    :due_on
  t.boolean :active, null: false, default: true
  t.integer :lock_version, null: false, default: 0
  t.timestamps
end

create_table :tasks, id: :uuid do |t|
  t.references :project, type: :uuid, null: false, foreign_key: true
  t.string  :name, null: false
  t.boolean :done, null: false, default: false
  t.timestamps
end
```

Add `scaffold` and a configuration to both models:

```ruby
# app/models/project.rb
class Project < ApplicationRecord
  scaffold :auditing, :commenting     # :auditing: audit trail, recycle bin, audit columns; :commenting: comments
                                      # (:public: open to everyone; :private: your own authorization)

  has_many :tasks, inverse_of: :project

  validates :name, presence: true, uniqueness: true

  def to_label = name                 # how a record is named in lists, selects and messages

  def self.vs_config
    {
      menu: { name: 'projects', label: 'Projects', icon: 'fa-folder', order: 100 },
      list:   { columns: [ :name, :active, :due_on, :tasks ] },
      create: { columns: [ :name, :description, :due_on, :active ] },
      columns: {
        description: { form_ui: :editor },          # rich-text editor
        due_on: { css_class: 'vs-center' },
        tasks: { search_sql: 'tasks.name' }         # searchable through the association
      },
      search: { columns: [ :name, :active, :due_on ], optional_columns: [ :tasks ] }
    }
  end
end
```

Put `scaffold` at the top of the class, so the features a model uses are seen
at a glance. It must come before the model's own `before_update` /
`around_update` callbacks: the audit trail records each update's changes before
those run.

```ruby
# app/models/task.rb
class Task < ApplicationRecord
  scaffold :auditing
  belongs_to :project, inverse_of: :tasks
  def to_label = name
  def self.vs_config = { list: { columns: [ :name, :done, :project ] } }   # no menu: reached through projects
end
```

The count opens a model's own screen, so `Task` is scaffolded too, even
without a menu entry of its own.

Restart the server. You now have:

- a **Projects** menu entry, linking to `/admin/projects`;
- a list with paging, sorting, text search and advanced search, where each
  user can hide columns, drag them into their own order and sort by several
  columns;
- **New**, **Edit**, **Delete** and **Properties** (show) in each row's context
  menu (right-click or double-click; on touch screens the row's ⋮ button or a
  long-press), plus batch edit and batch delete when rows are marked;
- a count of tasks per project. Clicking it opens the project's tasks nested
  under its row, where **New** adds a task to that project;
- an **Audits** column and a **Recycle bin** entry in the list's menu
  (`:auditing`), and a **Notes** column with the comments users leave on each
  project (`:commenting`, see [Comments](#comments));
- with `include VueScaffold::Serializable`, also **Export** and **Import**
  (see [Export and import](#export-and-import)).

Everything not given is derived from the table: labels from the model's
translations (`human_attribute_name`), inputs from column types, required
fields from `NOT NULL`, uniqueness from unique indexes, and select boxes for
`belongs_to` associations.

---

## Model configuration (`vs_config`)

`def self.vs_config` returns a hash. Every key is optional. Symbols used as
labels are translated with `I18n.t`.

```ruby
def self.vs_config
  {
    label: 'Projects',                 # screen title (default: the model's plural human name)
    menu: { ... },                     # navigation menu entries, see Menus
    list:   { columns: [...] },        # columns of the list
    show:   { columns: [...], groups: [...] },  # the Properties view
    create: { columns: [...], groups: [...], execjs: '...' },  # the New form
    update: { columns: [...], groups: [...] },  # the Edit form (default: same as create)
    batch:  { columns: [...], update: true, delete: true },     # batch edit form; false disables
    search: { columns: [...], optional_columns: [...], text: [...] },
    sorting: { name: :asc },           # default order (default: updated_at desc)
    includes: [ :owner ],              # eager loading for the list
    columns: { name: { ... }, ... },   # per-column options, see below
    actions: { ... },                  # built-in action overrides and custom actions
    contextmenu_label: 'Project'       # header of the list's context menu
  }
end
```

### Which columns appear where

| Key | Default when omitted |
| --- | --- |
| `list.columns` | every column except `id`, `*_id`, `lock_version`, timestamps and custom types (below), plus associations |
| `show.columns` | `id` + the list columns |
| `create.columns` | every editable column (not `id`, `lock_version`, timestamps, generated columns, custom types) |
| `update.columns` | the create columns |
| `batch.columns` | the update columns that are neither unique nor associations |
| `search.columns` | list columns that have a `search_sql` |
| `search.text` | string, `citext` and text columns among the list columns (searched by the text box) |
| `search.optional_columns` | none; extra fields a user can add to the advanced search |

A name in a column list doesn't have to be a database column. Associations
(`:tasks`, `:owner`) and **virtual columns** (any name with a
[column hook](#column-hooks-computed-values-and-custom-inputs)) work too.

`scaffold :auditing` appends `audits`, `updated_by` and `updated_at` to the
list and show views; `:commenting` appends a `notes` column, labeled Notes (see
[Comments](#comments)).
Permissible models get a `permissions` column in the list (hide it with
`list: { permissions: false }`).

**Each user can hide and reorder list columns for themselves.**
Right-clicking a column header, or **Columns...** in the list's menu (on
phones, where there are no headers, and on iPhones and iPads, which have no
long-press menu), opens a Columns menu: hide that column, tick any list
column on or off (the menu stays open), show them all again, or drag a
column by its grip to another place (mouse or touch; **Default order** goes
back). One column always stays. The choice is kept per model in the user's
preferences (`data.preferences.<Model>.hidden_columns` and `column_order`; a
visitor's in the session), without an audit entry, and is sent with every
list of that model as `preferences`. It's saved by
`PUT /<model path>/preferences` over the socket. An admin simulating a user
keeps their own layout.

### Built-in actions

`create`, `list`, `update`, `delete` and `show` are always there. Turn one off
with `actions: { delete: false }`, or override parts of it:
`actions: { delete: { confirm: false, label: 'Remove' } }`. Turn off row
marking with `actions: { mark: false }`.

### Form groups

Split a long form into sections:

```ruby
create: {
  columns: [ :name, :email, :phone, :admin, :enabled ],
  groups: [
    { label: 'Profile', columns: [ :name, :email, :phone ] },     # or a Symbol: a translation key
    { label: 'Access', columns: [ :admin, :enabled ] }
  ]
}
```

Each group is a tab. Columns in no group go to a first tab, **General**. A
tab holding an invalid field is marked red, and after a refused save the
form opens the first tab with an error.

### Column options

```ruby
columns: {
  name: {
    label: 'Project name',          # or a Symbol, translated
    description: :name_help,        # help text under the input (Symbol: translated)
    form_ui: :string,               # input used in forms
    ui: :string,                    # output used in lists and show
    search_ui: :string,             # input used in the advanced search
    css_class: 'vs-center',         # list cell class: vs-center, vs-wrap, vs-datetime, vs-tight
    sortable: true,
    sort_sql: 'LOWER(projects.name)',
    search_sql: 'projects.name',    # SQL expression the search compares against
    required: true,                 # default: NOT NULL
    show_nested_column: true,       # keep this column when the list is nested under its parent
    options: { ... }                # passed to the input, see below
  }
}
```

**Inputs (`form_ui`).** The default comes from the column type:

| `form_ui` | Use |
| --- | --- |
| `:string` | one-line text (default for strings and `citext`) |
| `:text` | multi-line text (default for `text` and `xml`) |
| `:editor` | rich text (Tiptap): headings, lists, links, tables, images, code, YouTube |
| `:integer`, `:decimal` | numbers (`oid` an integer; `money` a decimal shown with 2 places, searched as a number) |
| `:date`, `:time`, `:datetime` | the browser's date, time or date-and-time picker, by column type (`timestamp` and `timestamptz` alike). A date-time is picked and shown in the user's local time and saved as that moment; dates and times of day are never shifted by a time zone |
| `:checkbox` | booleans |
| `:select` | a choice list (default for `belongs_to`, Rails enums and PostgreSQL enums) |
| `:file` | a file: its name (a download link), size and, for an image, a small preview; buttons to choose another and to remove it (default for `bytea` columns; set it on a `text` column to keep the file there in base64) |
| `:duration` | hours, minutes and seconds boxes, for a number of seconds (default for `interval` columns; set it on an integer column that holds seconds) |
| `:password` | password with confirmation (`options: { match: :password }`) |
| `:otp` | one-time code |
| `:array` | a list, one field per item with − to remove it, + (or Enter) to add one, and a grip to drag it to another place (mouse or touch) (default for PostgreSQL array columns). Each item gets its type's input: numbers, the date, time or date-time picker, a select of a PostgreSQL enum's values, or text checked against its format (`inet[]`, `uuid[]`, ...) and length |
| `:json` | JSON text, pretty-printed and checked as typed, parsed on save ("Not valid JSON" refused); lists show it compact (default for `json` and `jsonb` columns listed in the config; they are left out of default forms) |
| `:range` | from and to, of numbers, dates or date-times; either left blank is open (default for `int4range`, `int8range`, `numrange`, `daterange`, `tsrange`, `tstzrange`) |

An array column is saved as the list of its items, blank ones dropped (a
single string sent by an API client is a list of one). Lists and the
Properties view show the items as tags; the column is searched as text, its
items joined by spaces.

**Limits from the schema.** A `varchar(n)` column takes at most *n*
characters (`maxlength`), a `decimal(p,s)` column numbers within its digits
(`decimal(5,2)`: -999.99 to 999.99, in steps of 0.01, shown with 2 places),
and integer columns their type's range (`smallint`: -32,768 to 32,767). The
inputs know them as typed, and a save past them is refused with a message
("At most 10 characters", "At most 999.99"), never a database error. Set
`maxlength:`, `minimum:` or `maximum:` in a column's `options` to narrow
them.

**Ranges.** A range column is edited as from and to; leaving either blank
makes that end open ("from 5", "until 10"), both blank no range. Both ends
are in the range. A discrete range (`int4range`, `int8range`, `daterange`)
reads back as its first and last value (PostgreSQL keeps `[1,10]` as
`[1,11)`; the form shows 1 to 10); a continuous one (`numrange`, `tsrange`,
`tstzrange`) can exclude its end ("End excluded"). An end before the start
is refused. API clients may also send PostgreSQL's own text (`"[1,11)"`).
Ranges are searched as that text. The audit trail and exports keep them as
that text too, so restores and imports read them back as they were.

**Database rules.** What the database refuses comes back as a message, not
a failure (in the database's own words only for a value or rule it refuses,
or a trigger's `RAISE`; anything else reads "The database refused it"): a unique index ("has already been taken"), a foreign key to a
row that doesn't exist ("Does not exist") or a delete of a row still used
elsewhere ("It is still used by tasks"), a not-null column ("can't be
blank"), a check constraint ("Not allowed (badges_points_check)") and an
exclusion constraint ("Overlaps another record"). A message shows under the
field of the column the rule covers, or, for the record as a whole, in a
dialog over the form; batch edits and deletes list it per record. Each save
runs in a savepoint, so the transaction around it carries on.

**Rails enums** (`enum :status, { draft: 0, active: 1 }`) are selects of
their keys, in forms and the search, labeled by the translation
`activerecord.attributes.<model>.<enum plural>.<key>` (`statuses.draft`) or
the key humanized. Values go in and out as keys, as Rails gives them.

**PostgreSQL enums** (`create_enum :mood, %w[sad ok happy]`, `t.enum :mood,
enum_type: :mood`) are selects of the type's values in their order, read from
the database, labeled like Rails enums (`moods.happy`) or the value
humanized.

**Generated columns** (`t.virtual :total, as: 'price * qty', stored: true`)
are computed by the database: lists and the Properties view show them; they
are left out of forms (read-only if a form lists them) and a value sent for
one is dropped.

**Custom types.** `jsonb`, `json`, `hstore`, `tsvector` and the geometric
types (`point`, `line`, `lseg`, `box`, `path`, `polygon`, `circle`) hold
structures or computed values: they are left out of default lists and forms.
A `json` or `jsonb` column listed in the config gets the JSON editor
(`form_ui: :json`, searched as its text); for any of them, a [column
hook](#column-hooks-computed-values-and-custom-inputs) gives an input of
your own.

**Durations.** A `:duration` input sends seconds; an `interval` column takes
them as they are and sends its value back in seconds. Lists show `1:30:00`.

**Formats.** Network addresses (`inet`, `cidr`), MAC addresses (`macaddr`),
UUIDs (`uuid`) and bit strings (`bit(n)`: exactly *n* 0s and 1s; `bit
varying(n)`: at most *n*) are checked as typed and again on save, with a
message under the field for a value that is not one (`192.168.1.500`, a
`cidr` with host bits like `10.0.0.5/8`). Three options do the same for string columns:
`url: true` (an http or https address, opened in a new tab from lists),
`tel: true` (a phone number, a `tel:` link in lists) and `color: true` (the
browser's color picker, `#rrggbb`, shown with a swatch). A save with a value
that does not fit is refused (406) with the messages by column, as
validation errors are.

**Files** are kept in the record's own row, in a `bytea` column (the bytes)
or a `text` column declared `form_ui: :file` (base64): no storage service,
no table of attachments.

```ruby
# t.binary :contract; t.text :photo
columns: {
  contract: { options: { accept: '.pdf,image/*', max_size: 5.megabytes } },
  photo: { form_ui: :file, options: { accept: 'image/*' } }
}
```

- The file's name, type and size are kept in the record's `__vs_data__`
  column (the gem's jsonb column, added to the table of every model with a
  file column, audited or not):
  `{ "files": { "contract": { "filename": "terms.pdf", "content_type": "application/pdf", "size": 67835 } } }`.
  Uploads write it with the file, so lists show the name, type and exact
  size without reading the file.
- **Keeping them in step is the app's job** when its own code writes a file
  column: `VueScaffold::Attachments.assign(record, :contract, { 'filename' =>
  'terms.pdf', 'bytes' => data })` writes the file and its entry together
  (`:remove` takes both out). A file written without its entry (raw SQL, a
  plain attribute write) still shows, with a name made from the record's
  label, its type found from its bytes when the record is loaded (forms,
  downloads), and its size from the database.
- `config.attachment_max_size` (10 MB by default) is the largest file any
  column takes; a column's `max_size:` (bytes) can only lower it. `accept:`
  lists the extensions and MIME types a column takes, as the file input
  has it (`.pdf`, `image/png`, `image/*`). Both are checked when a file is
  chosen and again on save (refused with 406 and a
  message under the field). A form sends a new file over the WebSocket in
  base64, a third larger than the file; a WebSocket message is at most 64 MB.
- Lists show the file's name and size, read from the database without
  loading the file. Downloads are HTTP (below). Only PNG, JPEG, GIF, WebP
  and AVIF images are ever shown in the page (`&inline=1`, the form's
  preview); everything else is a download, served sandboxed.
- **Large files stream.** A download never loads the file with its record:
  a `bytea` file over 2 MB is sent in 1 MB pieces, each read alone from the
  database, so a server holds one piece, not the file. A file changed while
  it streams stops short rather than mixing two. Pieces are read cheaply
  only from a value PostgreSQL keeps uncompressed: most files (images, PDF,
  zip, office documents) are compressed already, so keep the column so
  (`ALTER TABLE documents ALTER COLUMN body SET STORAGE EXTERNAL`, or
  `change_column :documents, :body, :binary` then that statement in a
  migration). A compressed value, and a file in base64, is read whole.
- File columns are searched by having one or not (never as text), and never
  sorted or batch-edited.
- The audit trail keeps `bytea` values in base64 (a file in a `text` column
  is base64 already) and `__vs_data__` with the row, so restoring a version
  brings its file back with its name and type (`created_by`/`updated_by`
  stay as they are), and the recycle bin brings back a deleted record's
  files. A restore's preview shows each file's name and size.
- Exports carry `bytea` in base64 and the files' entries of `__vs_data__`
  (nothing else of it). An import keeps them; `created_by`/`updated_by` are
  the importer's.

**Files over HTTP, for the app's own pages and programs.** The same
endpoint the gem's screens download from also uploads and removes, so an
app with another front end, or plain Rails views, needs no controller,
route or renderer of its own for a record's files:

| Request at `<record path>/attachment?column=<column>` | Does |
| --- | --- |
| `GET` (`&inline=1`: an image, for `<img src>`) | the file |
| `POST` or `PUT`, multipart `file` (or JSON `{ "file": { "filename", "data" } }`, data in base64) | puts a new file |
| `DELETE` (or `POST` with `_method=delete`, from an HTML form) | removes it |

- Signed in by the session (the site's own pages; state-changing requests
  pass `VueScaffold::OriginCheck`) or by an [API token](#authentication)
  (headers `Token-Login`, `Token-Key`, optional `Token-Operator`).
- Checked like the screens: the model's rules (a public model: anyone; one
  without rules: site admins), the record's `read` permission and the
  column's (the model's and the record's `authorized_column_for?`) to
  download; `update` to change. A change runs the size and type checks,
  saves the record (audited, pushed to open screens) and answers JSON:
  `200 { "column", "file": { "filename", "content_type", "size", "url" } | null, "lock_version" }`,
  `406 { "errors": { "<column>": [ "..." ] } }`, `409` when a sent
  `lock_version` is no longer the record's, `413` for a request larger than
  a file of the column could make (refused before its body is read), or
  `403`/`404`.
- Only columns the screens show are served: downloads for a column of the
  list, Properties or forms; changes for a column of the update form. A
  file only the app's own pages or programs handle declares it:
  `brief: { options: { http: true } }`.
- A plain HTML form can send `redirect_to` (a path of this site): the answer
  is a redirect there, with `flash[:alert]` holding the messages of a
  refused change.
- The record path is the scaffold's (`/admin/projects/<id>`). Helpers build
  it: `VueScaffold::Attachments.url(record, :contract, inline: false)`, and
  in views `vs_attachment_url(record, :contract)` and
  `vs_attachment(record, :contract)` (`{ 'filename', 'content_type', 'size', 'url' }` or nil).
- **Public links, for visitors.** `public: true` on any of these helpers
  makes a link anyone can download from: no sign-in, no permission check.
  It carries a token signed with the app's secret key for that record's
  column only (it opens no other file and allows no change), and the file's
  link secret. Give it only where the file may be public: a link in a
  public page or an email. The file served is the column's current one.
- **Ending public links.** The link secret is random, kept in the file's
  `__vs_data__` entry (`files.<column>.link_secret`), and made the first
  time a public link is asked for; later links reuse it. A download needs
  the token's secret to still be the file's, so
  `VueScaffold::Attachments.reset_public_links(record, :contract)` (a new
  secret) ends every link given out before; links made after it work.
  Removing the secret, or the file, ends them too; replacing the file keeps
  them (they serve the new one). A link also ends when it expires
  (`expires_in: 1.day` or `expires_at:`; none by default). Restores and
  imports keep the record's own secret, never a copy's, so they never
  bring back links that were ended; exports leave secrets out.

```erb
<% if (file = vs_attachment(@project, :contract)) %>
  <%= link_to "#{file['filename']} (#{number_to_human_size(file['size'])})", vs_attachment_url(@project, :contract) %>
<% end %>

<%# on a public page: visitors download it %>
<% if (brochure = vs_attachment(@product, :brochure, public: true)) %>
  <%= link_to brochure['filename'], brochure['url'] %>
<% end %>
<%= image_tag vs_attachment_url(@product, :photo, inline: true, public: true) if vs_attachment(@product, :photo) %>
<%= form_with url: vs_attachment_url(@project, :contract), multipart: true do |f| %>
  <%= f.file_field :file, accept: '.pdf' %>
  <%= hidden_field_tag :redirect_to, project_path(@project) %>
  <%= f.submit 'Upload' %>
<% end %>
```

```sh
curl -X POST -H "Token-Login: sync" -H "Token-Key: $TOKEN" \
     -F file=@terms.pdf "https://example.org/admin/projects/$ID/attachment?column=contract"
```

In the app's own controllers (no permission checks: the app decides),
`VueScaffold::Attachments.assign(record, :contract, params[:file])` puts an
uploaded file (or `:remove`) in the record with its entry, to save after;
`VueScaffold::Attachments.read(record, :contract)` gives
`{ 'data', 'filename', 'content_type', 'size' }` for `send_data`.

**Search inputs (`search_ui`)** follow the form input. Number columns get
number operators (=, >, between, ...), dates and times get ranges, and
strings get contains/starts with/.... A date-time searched for is the user's
local time: the browser sends its time zone with each request. Set `search_ui: :select` with `options: { select: ... }`
to search by a fixed list. Set `search_ui: :duration` on an integer column that
holds seconds (a run time, a call length) to search it with hours, minutes and
seconds boxes: `1:30:00` finds 5400.

**Common `options`:**

| Option | Effect |
| --- | --- |
| `select: { 'a' => 'Apple', 'b' => :banana }` | choices for a select (`value => label`; Symbol labels are translated) |
| `email: true` | validates an email address |
| `url: true`, `tel: true`, `color: true` | a web address, phone number or color: the matching browser input, checked as typed and on save, shown as a link or with a swatch |
| `minlength:`, `maxlength:`, `minimum:`, `maximum:`, `step:`, `precision:` | length and number limits (`precision`: decimal places shown); `maxlength`, `minimum`, `maximum` are also checked on save. The schema sets them for `varchar(n)`, `decimal(p,s)` and integer columns |
| `match: :password` | must equal another field (password confirmation) |
| `placeholder:` | input placeholder (default: translation `placeholders.<model>.<column>`) |
| `dependencies: [ :other_column ]` | when this input changes, the form is re-rendered on the server and the listed columns updated (dependent selects) |
| `readonly: true`, `disabled: true`, `autofocus: true` | the usual |

### Running code after a form opens

`create: { execjs: "..." }` evaluates a JavaScript snippet in the scaffold
component when the form opens (`update` inherits it). Use this sparingly; a
[column hook](#column-hooks-computed-values-and-custom-inputs) or
`dependencies` is usually better.

---

## Column hooks: computed values and custom inputs

Define methods in a `ScaffoldColumns` module inside the model. They run on the
server inside the request handler, with access to `@user` (the current user),
`@records` (the rows being listed), `params` and `action_name`.

The method name is `<singular>_<column>_<kind>`, where `<singular>` is
`model_name.singular` (`Project` → `project`, `Billing::Invoice` → `billing_invoice`):

```ruby
class Project < ApplicationRecord
  module ScaffoldColumns
    # List cell. Return { value:, html:, style:, sort_value:, tooltip: }
    def project_name_column(record, config)
      overdue = record.due_on && record.due_on < Date.today
      { value: record.name, style: (overdue ? 'color: red' : nil), sort_value: record.name }
    end

    # A virtual column: any name in a column list that has a hook
    def project_progress_column(record, config)
      done = record.tasks.where(done: true).count
      { value: "#{done}/#{record.tasks.count}" }
    end

    # Properties (show) value, when it should differ from the list cell
    def project_progress_show_column(record, config)
      "#{record.tasks.where(done: true).count} of #{record.tasks.count} tasks done"
    end

    # Form input: { 'ui' => ..., 'value' => ..., 'options' => { ... } }
    def project_owner_form_column(record, config)
      people = VueScaffold::User.where(enabled: true).order(:name).pluck(:id, :name).to_h
      { 'ui' => 'select', 'value' => record.try(:owner_id), 'options' => { 'column' => 'owner_id', 'select' => people } }
    end
  end
end
```

- List cells: `value` is shown (HTML-escaped); `html` is shown as HTML
  instead. `style` is an inline style for the cell. `sort_value` is what
  the cell sorts by when the client sorts the page. `tooltip: { url: }`
  shows the result of that scaffold URL when the pointer rests on the cell.
- For an **association** column the hook may also return `link`: `true` to
  make the cell open the associated record (default: when the user may read
  it), `false` for plain text, or HTML to show as the link.
- To avoid one query per row, look at the whole page in `@records` once and
  memoize the result (`@counts ||= ...`).
- A method named without the model prefix (`progress_column`) applies to
  every model.

Virtual columns need their hook. To make one sortable or searchable, give it
`sort_sql:` / `search_sql:` in `columns:`.

---

## Associations and nested lists

Associations are where VueScaffold saves the most work. Declare them on
your models the usual Rails way, put them in your column lists, and every
screen links them together. This section uses three models:

```
Project ──< Task ──< TimeEntry          a project has tasks; a task has time entries
              │
              └──> User (assignee)      a task belongs to a user
```

```ruby
class Project < ApplicationRecord
  scaffold
  has_many :tasks, inverse_of: :project
  def to_label = name
  def self.vs_config
    { list: { columns: [ :name, :tasks ] } }                       # :tasks shows a count
  end
end

class Task < ApplicationRecord
  scaffold
  belongs_to :project, inverse_of: :tasks
  belongs_to :assignee, class_name: 'VueScaffold::User', optional: true
  has_many :time_entries, inverse_of: :task
  def to_label = name
  def self.vs_config
    {
      list:   { columns: [ :name, :project, :assignee, :done, :time_entries ] },
      create: { columns: [ :project, :name, :assignee, :done ] },
      columns: {
        project:  { search_sql: 'projects.name', sort_sql: 'projects.name' },
        assignee: { search_sql: 'users.name',    sort_sql: 'users.name' }
      }
    }
  end
end

class TimeEntry < ApplicationRecord
  scaffold
  belongs_to :task, inverse_of: :time_entries
  def to_label = "#{hours}h on #{worked_on}"
end
```

Two rules make everything below work:

1. **Declare `inverse_of` on both sides** of each `belongs_to`/`has_many` pair.
   VueScaffold uses it to find the parent column of a nested list.
2. **Scaffold both models.** A count or link only opens something when the
   other model has a screen.

### `belongs_to`: a select in forms, a link in lists

**In forms**, `belongs_to :project` becomes a **select** listing the projects
the user may read (`Project.authorized_query(user)`), oldest first, each
labelled by `to_label`. It's required unless the association is
`optional: true`. The value saved is the foreign key (`project_id`), so put
the association name (`:project`), not the column (`:project_id`), in
`create.columns`.

**In lists**, the cell shows the parent's `to_label`. It's a link when the
user may read that parent; clicking it opens the parent's Properties without
leaving the list: in a pop-out window, or under the row with the
`panel_popout` setting off (see [The Vue client](#the-vue-client)).

**Sorting and searching** by a `belongs_to` need the SQL to compare, usually
a column of the parent's table, as in `Task` above:

```ruby
columns: {
  project: { search_sql: 'projects.name', sort_sql: 'projects.name' }
}
```

The parent's table is joined automatically for searching. For sorting, the
association must be in `list.columns`, because list columns that are
`belongs_to` are eager-loaded, which brings their table into the query.

**Self-referencing trees** work the same way, for example
`belongs_to :parent, class_name: 'Category', optional: true` with
`has_many :children, class_name: 'Category', foreign_key: :parent_id, inverse_of: :parent`.

### `has_many`: a count that opens a nested list

**In lists**, `has_many :tasks` in `list.columns` shows how many tasks each
project has, counting only the tasks the user may read. The count is a link
when the user may read tasks (or, when there are none yet, create them).

**Clicking the count opens the project's tasks.** It's a complete Task
screen, with paging, search, sorting, its own context menu and batch
actions, limited to that project. By default it opens in a pop-out window
(filling the screen on phones); with the `panel_popout` setting off, or
after the window's Restore button, it sits nested under the project's row:

```
┌ Projects ────────────────────────────────────────────┐
│ Apollo        3 tasks ◀── clicked                    │
│ ┃ ┌ Tasks ────────────────────────────────────────┐  │
│ ┃ │ Design      Alice   ✓   2 entries             │  │
│ ┃ │ Build       Bob         5 entries ◀── clicked │  │
│ ┃ │ ┃ ┌ Time entries ──────────────────────────┐  │  │
│ ┃ │ ┃ │ 4h on 2026-11-03                       │  │  │
│ ┃ │ ┃ │ ...                                    │  │  │
│ ┃ │ ┃ └────────────────────────────────────────┘  │  │
│ ┃ │ Launch      –                                 │  │
│ ┃ └───────────────────────────────────────────────┘  │
│ Gemini        0 tasks                                │
└──────────────────────────────────────────────────────┘
```

Inside a nested list:

- **The parent column is hidden.** Every row has the same project, so the
  Project column is left out. Keep it with `show_nested_column: true` on that
  column.
- **New records belong to the parent.** **New** in the nested list creates a
  task in Apollo: the project is filled in and left out of the form.
- **Nesting goes as deep as your associations.** A task's time entries open
  inside the task's row, inside the project's row. On phones, each level gets
  a thin vertical bar at its left edge, so you can count how deep you are.
- **Everything stays current.** Adding a task updates Apollo's count, also in
  other users' browsers (see [Live updates](#live-updates)).

**Sorting** by a `has_many` column sorts by the count, with no configuration.
**Searching** through it needs `search_sql`, and it usually belongs in
`search.optional_columns`. A project matches when any of its tasks match,
and is still listed once:

```ruby
columns: { tasks: { search_sql: 'tasks.name' } },
search: { optional_columns: [ :tasks ] }
```

**`has_many :through`** associations (`has_many :time_entries, through: :tasks`)
show counts and open nested lists for reading. New records created there
aren't linked to the parent, because a through association has no single
parent column. Create them from the direct association instead.

### Permissions follow the associations

`belongs_to` is also how permissions flow down (see
[Authorization](#authorization)). A group with `read` on project Apollo and
`permissible_descendants: true` sees Apollo's tasks and their time entries.
With `create` and descendants, it can add tasks and time entries inside
Apollo. That is exactly what the nested lists offer, so users browse and
work inside the parts of the data they were given.

### Polymorphic associations

A polymorphic `belongs_to`:

```ruby
class Attachment < ApplicationRecord
  belongs_to :record, polymorphic: true          # a Project or a Task
end
class Project < ApplicationRecord
  has_many :attachments, as: :record, inverse_of: :record
end
```

In forms, this becomes two selects:

- the **type**, listing every model with a `has_many ..., as: :record`
  pointing at `Attachment`;
- the **record** of that type, refreshed when the type changes.

The record select uses the type's class method `to_label(user)` when it
exists (return `[[id, label], ...]`), otherwise the records the user may read.
In lists, the link opens the right model's screen. On the other side,
`has_many :attachments, as: :record` counts and nests like any `has_many`.

### Custom choices in a select

The default select lists every record the user may read. To narrow it (only
active users), order it differently, or keep it short for a large table,
write a form hook for the column (see
[Column hooks](#column-hooks-computed-values-and-custom-inputs)). Return the
foreign key as `column`, and the choices as `select`:

```ruby
module ScaffoldColumns
  def task_assignee_form_column(record, config)
    people = VueScaffold::User.where(enabled: true).order(:name).limit(500).pluck(:id, :name).to_h
    { 'ui' => 'select', 'value' => record.try(:assignee_id),
      'options' => { 'column' => 'assignee_id', 'select' => people } }
  end
end
```

For **dependent selects**, where one choice limits another, mark the first
column with `options: { dependencies: [ :assignee ] }`. When it changes, the
form asks the server again, and the hook above sees the new value on
`record` (for example, list only the members of the chosen project).

### Eager loading

`belongs_to` list columns are eager-loaded for you. For anything else a
column hook reads per row, add `includes: [ ... ]` to `vs_config`, or compute
it once for the whole page from `@records` in the hook.

---

## Authentication

Who may sign in, and how: the gem's users, sessions and sign-in, single
sign-on ([below](#single-sign-on)), and API tokens for an app's API. What
a signed-in user may then do is [Authorization](#authorization).

- **Login:** a login form posts to `/admin/sessions` (under the mount
  path). Passwords are stored with `has_secure_password` (bcrypt). Repeated
  failures lock the account for a while (`session_lockout_attempts`,
  `session_lockout_expiry`).
- **Password reset:** after a failed login the dialog offers "Reset your
  password". The user gives their login and email, and a token is emailed
  (valid `session_reset_password_expiry` minutes; turned off with
  `session_reset_password_enabled`). Entering it lets them set
  a new password, which signs them in and emails a notice. A token guessed
  wrong `session_lockout_attempts` times stops working; a new one can be
  asked for after `session_lockout_expiry`.
- **One-time passwords (TOTP):** while setting a new password (a reset, or a
  change an admin forced), a user can turn on one-time passwords. They scan
  the QR code with an authenticator app and type a code from it, which proves
  the app is set up before it's required. The secret is made on the server.
  From then on, logging in asks for a code after the password. Each code
  works once, and wrong codes count towards the lockout. A password reset
  also asks for a code, so access to the user's email alone isn't enough,
  and it can't replace the secret. A user who lost their phone asks an admin
  to tick *Force password change* on the Users screen, which clears the
  one-time password; they set a new password (and can turn one-time
  passwords on again) at their next login.
- **Single sign-on:** any OpenID Connect provider, configured in a few
  lines. See [Single sign-on](#single-sign-on).
- **Immutable users:** service accounts (a kiosk, a shared screen) that only
  site admins see and change. A site admin ticks **Immutable** on the Users
  screen (the field shows only to site admins). An immutable user is never a
  site admin: ticking Immutable unticks and disables Admin, and a save with
  both is refused. Other users don't see them,
  in Users, Memberships or Sessions, and can't edit, delete or add them to
  groups; only site admins put them in groups. In their groups they hold
  what the groups grant, like any user, but they can't change their own
  account or reset its password, and their sessions never time out, expire
  or lock.
- **Sessions:** each login is a `Session` record, listed on the Sessions
  screen. Users in at least one group see every session but immutable
  users', read only: they can log out only the session they're using (users
  in no group see only that one). Admins see and log out any session.
  Logging out, deleting a session or disabling a user closes that
  user's open WebSockets immediately. Idle sessions time out.
  `VueScaffold::SessionsCleanupJob` deletes sessions not written for longer
  than `session_expiry` (immutable users' stay). Run it daily: Skiplock
  schedules it by its `CRON`; with another scheduler, enqueue it daily or
  run `bin/rails vue_scaffold:sessions:cleanup`.
- **API tokens:** a user's API token is reset from the Users screen (Security
  menu; shown once). The app's API signs requests in with it by including
  `VueScaffold::ApiAuthentication`:

  ```ruby
  class Api::V1::BaseController < ActionController::API
    include VueScaffold::ApiAuthentication

    def index
      render json: Project.authorized_query(current_api_user).pluck(:name)
    end
  end
  ```

  Each request sends `Token-Login` and `Token-Key` headers, and optionally
  `Token-Operator` (who uses the token: the audit trail shows
  `login (operator)` with the API path). `current_api_user` is the user.
  Wrong tokens are audited ("Wrong API token") and, after
  `session_lockout_attempts` of them, lock the login for API use (not for
  signing in on the site) for `session_lockout_expiry`. Refused requests
  answer 403.
- **Emails:** login, password reset and password change notices are sent
  through `config.parent_mailer`.

The settings these use (lockout, timeouts, password length, password reset)
are on the Configurations screen: see [Settings](#settings-the-configurations-screen).

---

## Single sign-on

Users can sign in through your organization's identity provider instead of
(or as well as) a password. VueScaffold speaks **OpenID Connect**, the
standard that Microsoft Entra ID (Office 365), Google, Okta, Auth0,
Keycloak, Authentik and most other providers implement.

### Setting it up

**1. Register your app with the provider.** You get a *client ID* and a
*client secret*. Register this redirect URI (where the provider sends users
back after they sign in):

```
https://admin.example.com/admin/sessions/authorize
```

**2. Keep the secret in your credentials** (`bin/rails credentials:edit`):

```yaml
sso:
  client_id: 1a2b3c...
  client_secret: s3cr3t...
```

**3. Configure the provider** in `config/initializers/vue_scaffold.rb`:

```ruby
VueScaffold.configure do |config|
  config.sso = VueScaffold::SSO::OpenIDConnect.new(
    issuer: 'https://login.example.com',   # the provider's issuer URL
    client_id: Rails.application.credentials.sso[:client_id],
    client_secret: Rails.application.credentials.sso[:client_secret]
  )
end
```

That's all. The login dialog now shows **Connect with single sign-on**
(change the text on the Translations screen, key `security.texts.sso_connect`).
Nothing else is needed: no extra gem, and the routes come with
`vue_scaffold`.

The issuer URL for some common providers:

| Provider | `issuer:` |
| --- | --- |
| Microsoft Entra ID (Office 365), one tenant | `https://login.microsoftonline.com/<tenant id>/v2.0` |
| Google | `https://accounts.google.com` |
| Okta | `https://<your domain>.okta.com` (or `.../oauth2/default`) |
| Auth0 | `https://<your tenant>.auth0.com/` |
| Keycloak | `https://<host>/realms/<realm>` |

If you're unsure, the provider's documentation lists a "discovery document"
or "OpenID configuration" URL: the issuer is that URL without
`/.well-known/openid-configuration`.

### What happens when someone signs in

1. The login dialog opens `/admin/sessions/sso` (under the mount path) in a
   popup. The server starts the
   sign-in (a random *state*, a *nonce* and a PKCE code verifier, kept in the
   session for ten minutes) and redirects to the provider.
2. The user signs in at the provider, which sends the browser back to
   `/admin/sessions/authorize` (under the mount path) with a one-time code.
3. The server checks that the callback carries the state it started (so a
   link someone else sends you cannot sign you in as them, and a used link
   cannot be replayed), and exchanges the code for an ID token, proving the
   PKCE verifier.
4. The ID token's signature is verified against the provider's published
   keys (fetched again when the provider rotates them), and so are its
   issuer, audience (your client ID), expiry and nonce. Unsigned and
   HMAC-signed tokens are refused.
5. A user is found for the token's claims (see below), signed in, and the
   sign-in is written to the audit trail. The popup tells the login dialog,
   which carries on where the user was.

When something goes wrong the dialog says so: the account is disabled, no
account uses this login, the user refused consent at the provider, or the
sign-in failed (an expired or forged callback, a token that doesn't check
out, the provider unreachable). The next attempt asks the provider for a
fresh login (`prompt=login`), so the user can pick another account. Details
of a failure go to `config.logger` at debug level.

The provider's endpoints come from its discovery document, so the server
needs to reach the issuer URL over HTTPS. It is fetched when someone first
uses single sign-on and cached for an hour.

### Which user signs in

By default the user whose email matches the token's **`email`** claim (case
doesn't matter). If the provider says that email is unverified
(`email_verified: false`), it isn't used.

**Another claim.** Some providers put the address you want in another claim,
or return several (a personal address in `email`, a work address in
`office365_email`, ...). Name the claim, or several to try in order:

```ruby
config.sso_email_claim = 'office365_email'
config.sso_email_claim = %w[office365_email email]   # the first one present
```

**New users.** An email no user has is refused, unless you allow sign-up:

```ruby
config.sso_signup = true
```

A user created this way gets the email, a login from the part before `@`,
and the name from the `name` (or `full_name`) claim. They have no
permissions until an admin adds them to groups. Only turn this on when the
provider admits only people you trust (one company's tenant, for example).
With a provider anyone can register with, like Google, keep it off or
decide yourself with `sso_user`.

**Your own rule.** For full control, give a lambda that returns the user to
sign in, or `nil` to refuse. It receives the verified claims and the request:

```ruby
# only your domain
config.sso_user = ->(claims, request) {
  email = claims['email'].to_s.downcase
  VueScaffold::User.find_by(email: email) if email.end_with?('@example.org')
}

# by the provider's stable account id ("sub"), which never changes even when
# the email does; the id is kept in the user's tokens after the first match
config.sso_user = ->(claims, request) {
  VueScaffold::User.where("tokens->>'sso_sub' = ?", claims['sub']).first ||
    VueScaffold::User.find_by(email: claims['email'].to_s.downcase)&.tap { |u| u.tokens['sso_sub'] = claims['sub']; u.save!(validate: false) }
}
```

With `sso_user` set, `sso_email_claim` and `sso_signup` aren't used.

### Provider options

```ruby
VueScaffold::SSO::OpenIDConnect.new(
  issuer: '...', client_id: '...', client_secret: '...',
  scope: 'openid email profile',   # the default; some providers offer only 'openid'
  redirect_uri: ->(request) { "https://#{request.host}/admin/sessions/authorize" }, # default: this host, under the mount path
  token_auth: :basic,              # :basic or :post: how the secret is sent (default: what the provider lists)
  params: { hd: 'example.org' },   # extra authorization parameters (Google: your Workspace domain)
  leeway: 60                       # seconds of clock difference tolerated
)
```

- **`scope`**: what the provider is asked for. `email` is usually needed for
  the `email` claim. Use only scopes the provider lists (`scopes_supported` in
  its discovery document); a provider that sends all its claims for `openid`
  alone may refuse others.
- **`redirect_uri`**: set it when the URL the provider must use differs from
  the one the app sees (behind a proxy that changes the host or scheme). It
  must match what you registered with the provider exactly.

### Your own provider

For a provider that doesn't speak OpenID Connect (plain OAuth 2, SAML through
a bridge, ...), set `config.sso` to any object with these two methods:

```ruby
class MySSO
  # Where the popup goes: the provider's login page. attempt carries
  # state, nonce, code_verifier, code_challenge, redirect_uri and prompt;
  # send the state (it comes back on the callback and is checked for you).
  def authorize_url(request, attempt)
    "https://login.example.com/authorize?" + {
      client_id: '...', redirect_uri: attempt.redirect_uri, state: attempt.state, response_type: 'code'
    }.to_query
  end

  # The callback's code turned into the user's claims (a Hash with at least
  # the email claim you match on). Raise VueScaffold::SSO::Error, or return
  # nil, to refuse.
  def claims(code, request, attempt)
    # exchange the code, verify what you got, return its claims
  end

  # Optional: the redirect URI (default https://<host>/<mount path>/sessions/authorize).
  def redirect_uri(request) = "https://#{request.host}/admin/sessions/authorize"
end
```

Providers written for earlier versions of the gem, with
`authorize_url(request)` and `token(code, request)` (an object whose
`params['id_token']` is the JWT), still work. The state is added to their URL
and checked for you, and the token's expiry is checked. Its signature isn't
(it came straight from the provider's token endpoint over HTTPS), so prefer
`OpenIDConnect` when the provider supports it.

### Notes

- Signing out of the app doesn't sign the user out of the provider.
- A user can have both a password and single sign-on.
- `/admin/sessions/authorize` (under the mount path) is also reachable with
  a locale prefix (`/en/admin/sessions/authorize`). Register the one you use.
- In tests, stub the provider's discovery document, keys and token endpoint
  (WebMock, for example), or set `config.sso` to a small fake object with the
  two methods above.

---

## Integrating an app with existing users

`VueScaffold::User` is the app's user model: sign-in, password resets,
one-time passwords, single sign-on, groups and permissions all go through it.
An app that already has a `users` table moves its people into
`admin.users` once, then builds on the gem's model. It doesn't keep two user
tables linked.

The steps, in order:

1. [Migrate the existing users](#1-migrate-the-existing-users) into
   `admin.users`, and point the app's references at them.
2. [Keep the `User` name](#2-keep-the-user-name) in the app's code
   (optional).
3. [Add the app's own columns and logic](#3-add-the-apps-own-columns-and-logic)
   to `VueScaffold::User`.

### 1. Migrate the existing users

Do it in one migration, timestamped after the gem's
(`20261201040000_create_vue_scaffold_schema`), so the gem's tables exist when
it runs. The gem's ids are UUIDs, so every column that refers to a user (a
`user_id`, `author_id`, ...) changes type as well. A temporary `legacy_id`
column on `admin.users` maps each old id to the new one.

```ruby
class MoveUsersToVueScaffold < ActiveRecord::Migration[8.1]
  REFERENCES = { posts: :author_id, orders: :user_id }   # every column that refers to public.users

  def up
    add_column 'admin.users', :phone, :string            # the app's own columns that stay
    add_column 'admin.users', :legacy_id, :bigint
    add_index 'admin.users', :legacy_id, unique: true

    # login, name and email are required, and login and email are unique.
    execute <<~SQL
      INSERT INTO admin.users (legacy_id, login, name, email, password_digest, admin, enabled, phone, created_at, updated_at)
      SELECT id, COALESCE(username, email), COALESCE(full_name, email), lower(email), encrypted_password,
             is_admin, locked_at IS NULL, phone, created_at, updated_at
      FROM public.users
    SQL

    REFERENCES.each do |table, column|
      add_column table, :"#{column}_uuid", :uuid
      execute <<~SQL
        UPDATE #{table} t SET #{column}_uuid = u.id FROM admin.users u WHERE u.legacy_id = t.#{column}
      SQL
      remove_column table, column                          # drops its index and foreign key
      rename_column table, :"#{column}_uuid", column
      add_index table, column
      add_foreign_key table, 'admin.users', column: column
    end

    remove_column 'admin.users', :legacy_id
    rename_table 'public.users', 'legacy_users'           # drop it once everything checks out
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end
end
```

What to look out for:

- **Passwords.** bcrypt hashes copy straight into `password_digest`, and
  everyone signs in with the password they had. This covers
  `has_secure_password` (`password_digest`) and Devise's default
  (`encrypted_password`), but not Devise with a `pepper`. Other schemes
  (Argon2, SHA, ...) can't be copied. Leave `password_digest` empty and set
  `force_password_change`, and people use *Reset your password* at their
  first login. With [single sign-on](#single-sign-on), matching by email
  needs no password at all.
- **Polymorphic references.** Rewrite the type as well as the id:
  `UPDATE notes SET owner_type = 'VueScaffold::User' WHERE owner_type = 'User'`.
- **Site admins.** `admin` is a site admin, who is never restricted. Other
  roles become groups and permissions (see [Authorization](#authorization)),
  set up on the screens or in a seed after the move.
- **The old sign-in.** Remove the app's own authentication (Devise, a
  `SessionsController`, a `current_user` helper). Controllers that include
  the gem's request context get `current_user`, which returns the signed-in
  `VueScaffold::User`. Everyone signs in again after the switch.
- **Code that used the old model.** Move its associations and methods into
  the `UserExtensions` concern (step 3), and delete `app/models/user.rb`.

### 2. Keep the `User` name

To keep writing `User` in the app's code (`User.find`, `User.where`, ...),
set `alias_user` in `config/initializers/vue_scaffold.rb`:

```ruby
VueScaffold.configure do |config|
  config.alias_user = 'User'
end
```

The gem defines `User = VueScaffold::User` once the app's code can load, and
again after every reload in development (each reload makes a new
`VueScaffold::User`). A plain `User = VueScaffold::User` line in an
initializer fails at boot with `uninitialized constant`, because the gem's
models can't load while initializers run. If the app still has a `User` of
its own (an `app/models/user.rb`), the gem stops with an error rather than
replace it. Delete that file once its code has moved (see below).

The alias is only a second name. Stored types stay `VueScaffold::User` (audit
entries, comments, polymorphic columns), and the screen, its URL (`/admin/users`)
and translations (`activerecord.models.user`) are the same with or without
it.

Associations still name the class in full:

```ruby
belongs_to :author, class_name: 'VueScaffold::User'
belongs_to :user, class_name: 'VueScaffold::User'   # also when the name is :user
```

Rails looks up an association's class by name and refuses one whose own name
is different, so `class_name: 'User'` (or a bare `belongs_to :user`) fails
with `Missing model class User`. Use the alias in code (`User.find`,
`User.where(...)`, `is_a?(User)`), not in association declarations.

### 3. Add the app's own columns and logic

The app adds columns to `admin.users` with ordinary migrations:

```ruby
class AddPhoneToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column 'admin.users', :phone, :string
    add_reference 'admin.users', :department, foreign_key: true   # public.departments
  end
end
```

Its own associations, validations, callbacks and methods go in a concern,
included from a `to_prepare` block (the one the initializer already has).
Override `vs_config` there to show the new columns on the Users screen. Call
`super` and add to what the gem defines rather than replacing it:

```ruby
# app/models/concerns/user_extensions.rb
module UserExtensions
  extend ActiveSupport::Concern

  included do
    belongs_to :department, optional: true
    has_many :posts, foreign_key: :author_id, inverse_of: :author
    validates :phone, format: { with: /\A\+?[\d\s-]+\z/ }, allow_blank: true
  end

  class_methods do
    def vs_config
      super.tap do |config|
        config[:list][:columns] += [ :phone, :department ]
        config[:show][:columns] += [ :phone, :department ]
        config[:create][:columns] += [ :phone, :department ]
        config[:create][:groups].first[:columns] += [ :phone, :department ]
      end
    end
  end

  def display_name = "#{name} (#{department&.name || 'no department'})"
end
```

```ruby
Rails.application.config.to_prepare do
  VueScaffold.configure do |config|
    config.alias_user = 'User'
  end
  VueScaffold::User.include UserExtensions
end
```

New columns are audited, exported and restored like the gem's own. A column
that holds a secret goes in `secrets` too
(`config[:secrets] += [ :pin_digest ]`); see
[Secrets: kept out of the trail](#secrets-kept-out-of-the-trail). Leave the
gem's columns, validations and callbacks as they are. Sign-in, the
authorization rules and the Users screen depend on them.

---

## Authorization

**Every scaffolded model uses authorization unless it says otherwise.** The
`scaffold` line chooses how:

| `scaffold ...` | Who may do what |
| --- | --- |
| (nothing) | the gem's groups and permissions: `VueScaffold::Authorizable` is included for you (see [The model](#the-model) below) |
| `:public` | everyone: every session, signed in or not, has full access to the model, its audit trail, recycle bin and comments |
| `:private` | the model itself: you define the rules, for apps with their own authorization (the gem's own models use it) |

```ruby
class Project < ApplicationRecord
  scaffold :auditing                 # the gem's permissions
end

class Announcement < ApplicationRecord
  scaffold :public, :commenting      # open to everyone, visitors included
end

class Ticket < ApplicationRecord
  scaffold :private, :auditing       # its own rules (below)
end
```

`:public` and `:private` exclude each other, and a public model must not
include `Authorizable`. Either mistake raises an error when the class loads. A
model that is not public and ends up with no rules at all (`:private` with
nothing defined) is for **site admins only**: forgetting something closes a
model, it never opens it.

### Public models

`scaffold :public` is for data meant for everyone: announcements, a public
directory, a shared notice board.

- Visitors who are not signed in can use it. The socket accepts them, their
  menu shows what they may use plus a **Sign in** entry, and every other model
  answers them 401, which opens the login dialog. A session whose user has
  expired or been disabled is still asked to sign in again.
- Their changes are audited with their IP address and no operator. Their
  comments have no author, and anyone may edit or delete comments on public
  records.
- On a site reachable from the internet, a public model is open to the
  internet: make public only what may be read and changed by anyone.

### Your own authorization (`scaffold :private`)

With `scaffold :private`, the gem's groups and permissions play no part: the
model answers the gem's questions itself. Use it for apps whose access rules
come from elsewhere (record owners, roles of their own, an external service).

The gem asks these questions (`permission` is a string: `'read'`, `'create'`,
`'update'`, `'delete'`, `'comment'`, `'recycle'`, `'recover'`, `'expunge'`,
or a [custom action's](#custom-actions) permission):

| Method | Asked for | Used by |
| --- | --- | --- |
| `self.authorized_query(user, permission = 'read', options = {})` | the records `user` may act on (a relation) | lists, counts, searches, other models' selects of this model, the visibility of its audit trail and comments |
| `self.authorized_for?(user, permission = 'read', options = {})` | whether to offer the action at all | the list, **New**, the menus |
| `#authorized_for?(user, permission = 'read', options = {})` | one record | show, edit, delete, comments on it, its name in other models' screens |
| `self.recycle_scope(user, audits, permission = 'recycle')` | the deleted records `user` may see, recover or expunge | the recycle bin (without it: admins only) |
| `self.authorized_column_for?(user, permission, column)` and `#authorized_column_for?` (optional) | one column | hiding columns, refusing their values |

```ruby
# Tickets belong to the user who opened them: owners see and handle their own,
# site admins everything, nobody else anything.
class Ticket < ApplicationRecord
  scaffold :private, :auditing, :commenting
  belongs_to :owner, class_name: 'VueScaffold::User'

  before_validation(on: :create) { self.owner ||= Thread.current[:current_user] }

  OWNER_PERMISSIONS = %w[read update delete comment recycle recover expunge].freeze

  # The tickets user may act on with permission.
  def self.authorized_query(user, permission = 'read', options = {})
    return none unless user.is_a?(VueScaffold::User) && user.enabled # a visitor: nothing
    return unscoped if user.admin?
    return unscoped if permission.to_s == 'create'
    OWNER_PERMISSIONS.include?(permission.to_s) ? unscoped.where(owner_id: user.id) : none
  end

  # Model level: signed-in users get the list and New (the list shows their own).
  def self.authorized_for?(user, permission = 'read', options = {})
    user.is_a?(VueScaffold::User) && user.enabled
  end

  # Record level: one ticket.
  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User) && user.enabled
    return true if user.admin? || permission.to_s == 'create'
    OWNER_PERMISSIONS.include?(permission.to_s) && owner_id == user.id
  end

  # The recycle bin: deleted tickets, by their last attributes.
  def self.recycle_scope(user, audits, permission = 'recycle')
    return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
    return audits if user.admin?
    audits.where("audits.data -> 'attributes' ->> 'owner_id' = ?", user.id.to_s)
  end

  def to_label = subject
end
```

Things to keep in mind:

- `user` may be `nil` (a visitor who is not signed in). Answer `none` /
  `false` unless the model should be open to visitors.
- Site admins are not let through for you: return everything for
  `user.admin?` yourself, as above.
- The user an admin simulates arrives as `user.simulated_user`; the example
  ignores simulation (an admin then keeps admin rights).
- `#authorized_for?` is also asked about records that are not in the database
  yet: a new one (New) and one being recovered from the recycle bin. Decide by
  the record's attributes (`owner_id == user.id`), as the example does, not by
  looking it up (`authorized_query(...).exists?(id: id)` is false for them).
- For speed, `#authorized_for?` may receive `options[:constraints]`: the ids of
  the records being asked about together (a page, a cascade). A model with many
  rows can answer them with one query and cache the result.
- To use the gem's permissions on top of your own rules, include
  `VueScaffold::Authorizable` and override only what differs.

### Mixed authorization

A public model next to models with rules (or models with different rules):
neither side reaches past the other's rules.

- Deleting a record also deletes the audited records below it, so each of
  them must be the user's to delete. Otherwise the delete is refused ("Deleting
  it would also delete ..."). The same goes for recovering from the recycle
  bin. This applies to every model, not only public ones.
- A search through an association never matches associated records the user
  may not read. Otherwise a search could reveal what they hold.
- An associated record's name, link and count show only to whoever may read
  it. A comment's author shows to whoever may read the comment.
- A public model's record can be put under (or moved to) only associated
  records the user may read.

### The model

- **Admins** (`users.admin = true`) are never restricted.
- **Users** belong to **groups** through **memberships**. A membership has a
  role: `0` member, `1` manager, `2` admin (a group admin, not to be
  confused with a site admin).
- **Groups** form a tree (`groups.parent_id`).
- **Permissions** belong to a group:

  | Column | Meaning |
  | --- | --- |
  | `name` | any name: the built-in `create`, `read`, `update`, `delete`, `recycle`, `recover`, `expunge` (see the recycle bin), or one of your own (see [Your own permissions](#your-own-permissions)) |
  | `item_type` | the model, e.g. `'Project'` |
  | `item_id` | one record, or `NULL` for the whole model |
  | `permissible_self` | applies to the record itself (or every record when model-wide) |
  | `permissible_descendants` | applies to the records **below** it, through `belongs_to` |
  | `enabled` | off = ignored |

A permission with neither flag is a **deny**: it removes access that another
grant would give.

**Descendants** are what make per-record grants practical. Given
`Task belongs_to :project`, a permission `read` on project *Apollo* with
`permissible_descendants: true` lets the group read every task of Apollo,
and anything further down that `belongs_to` a task, without separate grants.
`create` with descendants on Apollo lets the group create tasks *inside*
Apollo.

```ruby
group = VueScaffold::Group.create!(name: 'Apollo team')
group.permissions.create!(name: 'read',   item_type: 'Project', item_id: apollo.id, permissible_self: true, permissible_descendants: true)
group.permissions.create!(name: 'update', item_type: 'Project', item_id: apollo.id, permissible_self: false, permissible_descendants: true)
group.permissions.create!(name: 'create', item_type: 'Project', item_id: apollo.id, permissible_self: false, permissible_descendants: true)
VueScaffold::Membership.create!(group: group, user: alice)              # role 0: member
```

Alice can now see Apollo, and read, edit and create its tasks, but cannot
edit Apollo itself.

Admins manage all of this on the **Groups**, **Users**, **Memberships** and
**Permissions** screens.

### In your model

`VueScaffold::Authorizable` (included by `scaffold` unless `:public` or `:private`) gives the model:

```ruby
Project.authorized_query(user, 'read')     # the records user may read (an ActiveRecord relation)
Project.authorized_for?(user, 'create')    # may user create any project?
project.authorized_for?(user, 'update')    # may user update this one?
```

The screen calls one class method per action:
`list_authorized_for?`, `show_authorized_for?`, `create_authorized_for?`,
`update_authorized_for?`, `delete_authorized_for?`, and
`<custom action>_authorized_for?`. All have the signature
`(user, record = nil, options = {})`. Called without a record, the method
decides whether the action is offered at all; called with a record, it
decides per row. Override any of them for your own rules:

```ruby
def self.delete_authorized_for?(user, record = nil, options = {})
  return false if record&.locked?
  super
end
```

To hide or protect single columns, override
`authorized_column_for?(user, permission, column)` (class and instance
methods).

A model without `Authorizable` answers these questions itself (`scaffold
:private`); one that defines no rules at all is for site admins only.

To keep a `belongs_to` from carrying permissions down from a parent, list the
parent model in `SKIP_AUTHORIZATIONS = [ Owner ]` on the child.

### Your own permissions

A permission is just a name. You can grant any name and check it the same
way as the built-in ones. Everything above applies unchanged: per model or
per record, self and descendants, deny entries, delegation, admins never
restricted.

The built-in names:

| Name | Allows |
| --- | --- |
| `create`, `read`, `update`, `delete` | the standard screens: New, list and Properties, Edit, Delete |
| `recycle`, `recover`, `expunge` | the recycle bin: see deleted records, restore them, remove them for good |
| `serialize` | export records with everything below them (see [Export and import](#export-and-import)) |
| `deserialize` | import (restore) them |
| `comment` | add comments to a record, and replies to its comments (see [Comments](#comments)); on the gem's own users, groups, memberships and permissions, `update` decides instead |
| `dashboard`, `help` | site-wide, for no model or record: see the dashboard (and its status report), and the help pages and Help button. Site admins hold both; nobody else until a group is given them |

Say projects can be archived, and only some people may do it:

```ruby
# 1. Offer the name on the Permissions screen (actions that declare
#    permission: 'archive' add it to the list too)
VueScaffold.configure do |config|
  config.permissions = %w[archive]
end
```

```ruby
# 2. Grant it, like any permission: here on one project and everything below it
group.permissions.create!(name: 'archive', item_type: 'Project', item_id: apollo.id,
                          permissible_self: true, permissible_descendants: true)
```

```ruby
# 3. Check it wherever it matters
project.authorized_for?(user, 'archive')            # this project?
Project.authorized_for?(user, 'archive')            # any project at all?
Project.authorized_query(user, 'archive')           # the projects user may archive
```

For a context-menu action, declaring `permission: 'archive'` is enough: the
action is offered to users who hold the permission somewhere, and enabled on
the rows they hold it for. No `archive_authorized_for?` is needed (see
[Custom actions](#custom-actions)):

```ruby
actions: {
  archive: { type: :member, batch: true, permission: 'archive', label: 'Archive', icon: 'fa-archive' }
}
```

Define `archive_authorized_for?` yourself when the rule is more than the
permission, for example "may archive, and the project is finished". Your
method replaces the default:

```ruby
def self.archive_authorized_for?(user, record = nil, options = {})
  return false if record && !record.finished?
  (record || self).authorized_for?(user, 'archive', options)
end
```

### Delegation

Group **managers** manage the memberships of their groups and every subgroup:

- add existing users, or create new users while adding them;
- give the member or manager role, never admin;
- change or remove memberships, except those of group admins;
- move a membership only between groups they manage;
- edit the users of those groups (reset a password, change an email, ...),
  except site admins and anyone who is a group admin in any group.

Group **admins** can do all of that, give any role (admin included), and also:

- create child groups under their groups, at any depth, and edit or delete
  them;
- grant those child groups permissions, never more than the parent group
  holds;
- edit and delete users who belong to no group, and recover users from the
  recycle bin.

Editing a user means being able to sign in as them (a password reset), so a
group manager or admin edits a user only when they cover all of that user's
manager and admin rights: each of the user's manager memberships in a group
they manage, and each admin membership in a group they administer. Nobody but
a site admin edits a site admin.

> **Group managers and admins are highly privileged.** A user's plain
> memberships of other groups do not stop a manager or admin of one of their
> groups from editing them. So by resetting a member's password, a manager can
> sign in as that member and use every permission the member holds, in any
> group. Give the manager and admin roles only to people trusted with all the
> access of the users in their groups. The Role field in the membership and
> Add user forms says so (`security.texts.role_scope`, translatable).

Menus and help pages can require a role: they show to users whose highest
role in an active group is at least that role (site admins see everything).

Two further rules:

- When a group loses a permission, permissions it no longer covers are
  disabled all the way down its child groups.
- Group admins can't change the permissions of the groups they administer
  themselves, only of child groups below them.

Admins are not restricted by any of this, and their grants are left alone.
`bin/rails vue_scaffold:delegation:check` lists child group permissions that
go beyond their parent group.

### Simulating a user

Admins can **Simulate user** (Users screen, Security menu) to see the app
exactly as that user does. Logging out of the simulation returns to the
admin's own session.

---

## Audit trail and recycle bin

`scaffold :auditing` (or `include VueScaffold::Auditable`) records every
create, update and delete in `admin.audits`. Each entry holds the attributes
and changes, the operator, the IP address and its location (through
`config.ip2location`, see [IP locations](#ip-locations-ip2location)), and the time.

Who created and who last updated each record (`record.created_by`,
`record.updated_by`, the lists' **Updated by** column) are kept on the record
itself, in the gem's own `jsonb` column `__vs_data__`, so lists show them
without reading the audit trail. The gem adds that column to the table when it
is missing: at boot for every audited model and every model with a file
column, when a model calls `scaffold :auditing`, and when a model's
configuration first finds a file column. Adding a column with a constant
default is instant on PostgreSQL, even for large tables. The column never
appears on screen or in forms; exports carry only its files' entries (see
Files). Its name keeps it clear of the app's own columns.

`scaffold :auditing` adds to the screen:

- an **Audits** column with each record's history;
- a **Recycle bin** (in the list's context menu). Deleted records, together
  with the children deleted with them, can be **recovered**, or **expunged**
  for good. Recovery checks unique constraints first, so it never fails
  half-way.
- the permissions `recycle` (see the bin), `recover` and `expunge`.

Users see the audits of the records they may read, including the history of
deleted records they could read. IP addresses and locations are always shown:
the trail is for transparency.

### Restoring a version

Each `created`, `updated` and `restored` entry holds the record's whole row as
it was after that change, so a record that still exists can go back to any of
its versions. Open the record's **Audits** (its nested audit list) and choose
**Restore** on the version you want. The confirm dialog shows what would
change, field by field (now → restored, records by name), and warns when the
version can't be saved as it is (say, its name is taken). Deleted records
come back through the recycle bin instead.

A restore is an ordinary edit of the record:

- it is saved with the model's validations, its lock version and its
  callbacks, and other users' screens update live. A name taken since stays
  taken: the restore is refused with the reason;
- it needs `update` on the record, both as it is and where the version would
  put it (a version can't move a record to a parent the user has no rights
  on);
- only what users edit is put back: the columns of the model's update form
  that the user may change. Ids, timestamps, the lock version, columns that
  code maintains (counters, cache keys), columns added since (they keep their
  value), columns dropped since and secrets (below) are left alone;
- it is recorded as a `restored` entry with the changes, pointing to the
  version it came from (`meta['restored_from']`). To undo a restore, restore
  the version before it. The message after a restore lists each field it
  changed, old → new.
- if someone else changes the record between the preview and the
  confirmation, the restore is refused as a conflict instead of overwriting
  their change.

Any custom action can show such a preview: declare it with `preview: true`
and answer a request that has `_preview_` without changing anything:

```ruby
actions: { archive: { type: 'member', confirm: true, preview: true } }
# in action_archive:
#   return respond(@json.merge('_preview_' => { 'changes' => 1, 'text' => '<p>…what would happen…</p>' }), :ok) if params['_preview_']
```

`changes: 0` shows the text as information, with no confirmation. A
`lock_version` in the preview comes back with the confirmed request as
`_item_lock_version_`.

Only the record itself goes back, not the records below it: restoring a
project leaves its tasks as they are now.

### Secrets: kept out of the trail

Columns that hold secrets (password digests, API tokens, keys in links) are
declared in `vs_config`:

```ruby
def self.vs_config
  {
    secrets: [ :password_digest, :api_token ],
    # ...
  }
end
```

A secret is then:

- never written to the audit trail: not in a version's row, not in a deleted
  record's entry. Its changes show only that it changed
  (`"api_token": ["[secret]", "[secret]"]`);
- never restored, and never recovered: a record recovered from the recycle
  bin comes back with the column empty (or its default). A recovered user
  needs a new password;
- left out of the **default** list, show and form columns. Columns you list
  yourself appear as listed. Forms that *set* a secret keep working: the
  User form's `password` and `password_confirmation` are virtual fields
  (`has_secure_password`) that set `password_digest`, so passwords are still
  set and changed there; the trail records only that the digest changed;
- never sent to the browser as part of the scaffold config.

The gem's `User` declares `password_digest` and `tokens` (API, password
reset and one-time-password secrets). Export (backup) still includes
secrets, so that a restored database keeps its passwords: set
`serialization_encryption_key` to encrypt exports.

Entries recorded **before** a secret was declared still hold it. Remove it
once, for example in a data migration:

```ruby
class ScrubAuditSecrets < ActiveRecord::Migration[8.1]
  def up
    VueScaffold::Auditable.scrub_secrets!          # every audited model; or scrub_secrets!(VueScaffold::User)
  end

  def down = raise(ActiveRecord::IrreversibleMigration)
end
```

In code:

```ruby
VueScaffold::Audit.disable { Project.create!(name: 'Imported') }   # no audit entry
VueScaffold::Audit.nesting { parent.save!; child.save! }           # child entries nest under the parent's
VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'reset_api_token')
```

**Partitioned by month.** `admin.audits` is range-partitioned on `id`, so it
can grow to many millions of rows, and old months can be removed at once
(`DETACH PARTITION`, then `DROP TABLE`) instead of by a mass `DELETE`.
Removing a month also removes those deletions from the recycle bin.

- Audit ids are UUIDv7, which begin with their creation time, so each month is
  a range of ids. Ruby makes them (`SecureRandom.uuid_v7`), and the column's
  default makes them too for rows inserted another way: `uuidv7()` on
  PostgreSQL 18+, the gem's `admin.vs_uuidv7()` before 18. An id from
  elsewhere (say a UUIDv4) lands in the `audits_default` partition.
- Partitions exist for the current month and the three after it. They are
  kept ahead once a day per process, on the first request; for a cron job,
  run `bin/rails vue_scaffold:audits:partitions`, which also lists them.
- Lookups that don't name a time (by id, a record's history, the recycle bin)
  read each partition's indexes, which stays fast with years of partitions.
- An audit trail from before the gem (unpartitioned, UUIDv4 ids) is moved in
  by giving each entry a UUIDv7 made from its `created_at`, rewriting
  `parent_id` and `data['audit_id']` to match.

---

## IP locations (IP2Location)

The gem records the IP address of every audit entry, recycle-bin action and
session, and names the IP in security emails (new login, password reset,
password changed). It can also record **where** that address is, as
`City, Region (CC)`, when the app plugs in a lookup:

```ruby
config.ip2location = ->(ip) { IpLocation.lookup(ip) }  # "City, Region (CC)", or nil
```

The gem doesn't ship a location database: databases come with their own
licence terms, are large and change monthly. Without `config.ip2location`
the gem records only the address, and the Location column shows the IP.

How the gem calls the lookup:

- with a valid address as a string, IPv4-mapped IPv6 written as IPv4
  (`::ffff:1.2.3.4` arrives as `1.2.3.4`); loopback and invalid addresses
  are never looked up;
- when the entry is written: the place is stored with it, so later
  database updates don't rewrite history. Keep the lookup local and quick:
  it runs on every audited change;
- a blank result means unknown. An exception is logged as a warning and
  counts as unknown, so a missing or broken database never stops a save, a
  sign-in or an email.

Any source works (a database file, a paid service, a header your proxy
sets). The steps below use the IP2Location database, which has a free
edition.

### 1. Get a database (free LITE edition available)

[IP2Location](https://www.ip2location.com) publishes its databases in
several editions:

| | IP2Location LITE | IP2Location (commercial) |
|---|---|---|
| Price | free | paid subscription |
| Sign up | [lite.ip2location.com](https://lite.ip2location.com) | [ip2location.com](https://www.ip2location.com) |
| Accuracy | good for city-level labels | higher, more fields |
| Licence | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/): **attribution required** | commercial licence |
| Updates | monthly | monthly |

The gem needs country, region and city: that's **DB3**
(`IP2LOCATION-LITE-DB3`). Higher numbers add fields (time zone, ISP and so
on) the gem doesn't use.

1. Create a free account at [lite.ip2location.com](https://lite.ip2location.com)
   and accept the licence.
2. On your account page, copy your **download token**.
3. Choose the file: `DB3LITEBIN` covers IPv4 addresses only (IPv6 addresses
   are then unknown); `DB3LITEBINIPV6` covers IPv4 and IPv6 and is larger.

The LITE licence asks you to credit IP2Location wherever the data is used,
for example in your site's footer or About page:

> This site or product includes IP2Location LITE data available from
> <a href="https://lite.ip2location.com">https://lite.ip2location.com</a>.

Check the terms on the IP2Location site: they are IP2Location's, not the
gem's, and they can change.

### 2. Keep the token in credentials

```sh
bin/rails credentials:edit
```

```yaml
ip2location_token: your-download-token
```

### 3. Install the reader gem

```ruby
# Gemfile
gem 'ip2location_ruby'
gem 'csv'   # ip2location_ruby uses csv without declaring it (a bundled gem since Ruby 3.4)
```

```sh
bundle install
```

### 4. Download the database, and refresh it monthly

Download it once by hand, then on a schedule (IP2Location updates the
databases monthly). Keep it out of version control:

```ruby
# app/jobs/update_ip_location_job.rb
require 'open-uri'
require 'zip' # gem 'rubyzip', or unzip the file with the system's unzip

class UpdateIpLocationJob < ApplicationJob
  FILE = 'DB3LITEBIN'   # DB3LITEBINIPV6 for IPv4 and IPv6

  def perform
    token = Rails.application.credentials.ip2location_token or return
    dir = Rails.root.join('db', 'ip2location')
    FileUtils.mkdir_p(dir)
    zip = URI.open("https://www.ip2location.com/download/?token=#{token}&file=#{FILE}").read
    Zip::File.open_buffer(zip) do |archive|
      entry = archive.glob('*.BIN').first or return  # an error text instead of a zip: bad token or download limit
      tmp = dir.join("#{entry.name}.tmp")
      entry.extract(tmp.to_s) { true }
      File.rename(tmp, dir.join(entry.name))           # swapped whole: readers never see half a file
    end
  end
end
```

```sh
bin/rails runner UpdateIpLocationJob.perform_now   # first download
echo /db/ip2location >> .gitignore
```

Run the job monthly with your scheduler (cron, Solid Queue recurring tasks,
whenever, ...). The LITE download is limited to a few downloads per day per
token, so don't run it on every deploy or boot.

### 5. The lookup

```ruby
# app/lib/ip_location.rb
class IpLocation
  FILE = Rails.root.join('db', 'ip2location', 'IP2LOCATION-LITE-DB3.BIN').to_s  # ...-DB3.IPV6.BIN for the IPv6 file
  MUTEX = Mutex.new

  # "City, Region (CC)", or nil: no database yet, a private address, or one
  # the database doesn't cover (it answers those with error text in every
  # field, e.g. "INVALID IP ADDRESS").
  def self.lookup(ip)
    address = IPAddr.new(ip)
    return nil if address.private? || address.link_local?
    result = database&.get_all(ip)
    country = result && result['country_short'].to_s
    return nil unless country&.match?(/\A[A-Z]{2}\z/)
    place = [ result['city'], result['region'] ].map(&:to_s).reject { |v| v.blank? || v == '-' }.uniq
    "#{place.join(', ')} (#{country})".strip
  end

  # opened once, and again after the monthly update replaces the file
  def self.database
    mtime = File.mtime(FILE) rescue (return nil)
    MUTEX.synchronize do
      if @mtime != mtime
        @database = Ip2location.new.open(FILE)
        @mtime = mtime
      end
      @database
    end
  end
end
```

### 6. Hook it up

```ruby
# config/initializers/vue_scaffold.rb
Rails.application.config.to_prepare do
  VueScaffold.configure do |config|
    # ...
    config.ip2location = ->(ip) { IpLocation.lookup(ip) }
  end
end
```

Check it in a console:

```ruby
IpLocation.lookup('8.8.8.8')          # => "Mountain View, California (US)"
VueScaffold.ip_location('8.8.8.8')    # the same, through the gem
```

New audit entries and sessions now show the place in their Location
column, and security emails name it after the IP. Entries recorded before
keep showing their IP address.

---

## Comments

Records can carry comments from any number of users, and every comment can
have replies, which can have replies of their own, as deep as a discussion
goes.

`scaffold :commenting` turns it on for a model. It adds a **Notes** column
(`scaffold.texts.notes`) with the number of comments the user may read on
each record, for users who may comment in that model: site admins, users
whose groups hold the `comment` permission somewhere in it, everyone on a
public model, or whoever the model's own rules allow. Others don't see the
column (in lists or Properties). The gem's own users, groups, memberships
and permissions take no permission records: there, whoever may update a
record may comment on it (`VueScaffold.comment_permission(model)` says which
permission a model asks).
Clicking the count opens the record's comments, like any nested list (in a
pop-out window, or under the row):

- **New** adds a comment. It needs the `comment` permission on the record;
  the author is whoever is signed in.
- Each comment has its own **Notes** count, which opens its replies the
  same way, at any depth. Replying anywhere in a thread needs `comment` on
  the record at the top of the thread.
- Whoever may read the record reads the whole thread, replies by others
  included.
- Authors can always edit and delete their own comments. Changing or
  deleting someone else's needs `update` or `delete` on the record at the
  top of the thread. Deleting a comment deletes its replies, and both can be
  recovered from the recycle bin.

The column is called Notes so that a model listing comments of its own, like
Users (the comments a user wrote), doesn't show two Comments columns. The
**Comments** screen
(Maintenance menu) lists all the comments a user may read. New comments are
added on their record, not there. Leave the column out with
`list: { notes: false }`. In code: `record.notes`, and
`VueScaffold::Comment.create!(commentable: record, text: '...')` (the author defaults to
the signed-in user).

---

## Export and import

`include VueScaffold::Serializable` gives a model **Export** and **Import**
in its context menu: a backup of records with everything below them, to
restore later or move to another database.

| Menu entry | Does |
| --- | --- |
| **Export** (a row, or the marked rows) | downloads those records as a `.json` file |
| **Export all** | downloads every record of the list (under the parent row, in a nested list) |
| **Import (keep existing records)** | restores a file: adds the records that are missing, leaves the others as they are |
| **Import (overwrite existing records)** | the same, and puts the exported values back into records that exist |

**What a file holds.** Each record with all its columns, ids and timestamps
included, and everything below it: every `has_many` and `has_one`, all the
way down, including comments and their replies. Left out: the audit trail,
sessions, and the permission grants on records (they belong to the
destination database), plus `lock_version` and anything you list:

```ruby
class Project < ApplicationRecord
  include VueScaffold::Serializable
  self.serialization_skip_columns = %w[cached_total]
  self.serialization_skip_associations = %w[activity_logs]
end
```

A `belongs_to` is stored as a reference: the target's model, id and unique
columns (for example a user's `email`). A restore finds the target in the
destination database by id, or else by those columns, so a file moves
between databases even when ids differ.

**Restoring is all or nothing.** It runs in one transaction. Records are
matched by id, then by their unique columns. Children always land under the
record they're nested in. Validations and callbacks are skipped (a restore
puts back data that was valid where it came from, without side effects like
default records being created twice), but database constraints still apply.
The first problem stops the import, nothing is saved, and the message says
what went wrong: a reference that's not in this database, a record the user
may not import, or a constraint. Imported records get audit entries as usual.

**Who may export and import what.**

- Export includes only records the user holds `serialize` on. A grant with
  descendants on a parent covers what's below it.
- Import needs `deserialize` where each record lands: on the record when it
  exists, otherwise on the place it's created (a model-wide grant, or the
  parent it lands under).
- Admins may do everything.

**Encryption.** Set `serialization_encryption_key` on the Configurations
screen, and exports encrypt their records (AES-256-GCM, with a key derived
from the setting and a salt per file). The model name and version stay
readable. Importing needs the same key.

**The format** (version 3) is one readable JSON document; gzipped files are
accepted on import:

```json
{
  "format": "vue_scaffold", "version": 3, "model": "Project",
  "exported_at": "2026-12-01T08:00:00Z", "exported_by": "admin", "count": 1, "encrypted": false,
  "records": [
    {
      "id": "0195…", "name": "Apollo", "due_on": "2026-12-31", "data": { "created_by": "admin" },
      "owner_id": { "_ref_": "User", "id": "0193…", "key": { "email": "alice@example.com" } },
      "_children_": { "tasks": [ { "id": "…", "name": "Launch", "project_id": { "_ref_": "Project", "id": "0195…" } } ] }
    }
  ]
}
```

In code: `Project.serialization_export(user:, scope: Project.where(...))`
returns the JSON text, and `Project.serialization_import(text, user:, overwrite: false)`
returns a result with `ok?`, `counts` and `errors`. The menu entries are
built-in actions named `serialize`, `serialize_all`, `deserialize` and
`deserialize_overwrite`; turn one off with `actions: { deserialize_overwrite: false }`.

---

## Custom actions

Add context-menu entries in `vs_config` `actions:`, and implement them in a
`ScaffoldActions` module as `action_<name>`:

```ruby
class Project < ApplicationRecord
  def self.vs_config
    {
      actions: {
        archive: { type: :member, batch: true, confirm: true, permission: 'archive', label: 'Archive', icon: 'fa-archive' },
        report:  { type: :collection, label: 'Report', icon: 'fa-chart-bar' },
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
| `permission` | the permission it needs, built-in or [your own](#your-own-permissions): the action is offered when the user holds it, and enabled on the rows they hold it for |
| `batch: true` | also offered on marked rows; the action receives `params['_batch_']` with record id 0 |
| `confirm: true`, `confirm_text:` | ask first (a Symbol is translated) |
| `label`, `icon` (Font Awesome 5), `order` | how it looks |
| `hidden: true` | left out of the menu when disabled, instead of greyed out |
| `upload: true` / `upload_multiple: true` | pick file(s) and upload them (see [Actions that must stay on HTTP](#actions-that-must-stay-on-http)) |
| `client: 'name'` | run a JavaScript function in the browser instead (below) |
| `url` | only to call something other than this model's action |

**Who may run it.** With `permission:`, the permission decides. For any
other rule, define `def self.<name>_authorized_for?(user, record = nil, options = {})`:
called without a record, it decides whether the action is offered at all;
with a record, whether it's enabled on that row. The handler checks it again
when the action runs, so a forged request is refused too. An action with
neither is open to everyone who can see the list.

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
e.g. `/en/admin/projects`). `confirm: true` asks first. A thrown error or rejected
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
such actions on the model, and route them in your app:

```ruby
class Project < ApplicationRecord
  def self.vs_http_actions = %w[import]
end
```

```ruby
# config/routes.rb, in the vue_scaffold block
post 'projects/:id/import', to: 'projects#import'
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
end
```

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
  { name: 'work.report', parent: 'work', action: 'report', label: 'Report' }          # a collection action
]
```

When the app boots, every declared menu that is missing is created. Existing
declared menus get their parent and their link restored; labels, order,
icons and everything else stay as admins edited them. Menus created by hand
are never touched. A menu whose parent doesn't exist yet goes to the top
level and moves under its parent at a later boot.

A menu's `link` names a model (`'Email::Domain'`), a model's collection
action (`'VueScaffold::Configuration#clear_cache'`), `'vue_scaffold_root_path'`
for the dashboard (under the mount path, so a Home entry follows
`config.mount_path`), or a literal URL such as `'/'` (the app's own pages).

Other attributes: `i18n` (translated label), `display` (0, the default:
open the screen; 2: open the link in a new browser tab), `history`, `public`
(visible without login), `role`, `link_confirm`, `link_method`, `enabled`.

The boot sync is skipped in rake tasks and tests; seeds should call
`VueScaffold::Menus.sync!`. Turn it off with `config.sync_menus = false`.

---

## Dashboard

The gem's root, its mount path (`/admin` by default), shows widgets you
declare in the initializer, to users holding the site-wide `dashboard`
permission (site admins always; see [Your own permissions](#your-own-permissions)):

```ruby
VueScaffold.configure do |config|
  config.dashboard do |d|
    d.values('Version', area: :left, admin: true) { |user| { 'Release' => '1.2', 'Ruby' => RUBY_VERSION } }
    d.table('Database', area: :right, admin: true, columns: %w[Table Size]) { |user| [ [ 'users', '1 MB' ] ] }
    d.text('Disk usage', refresh: 300) { |user| `df -h /` }
    d.html('Notice') { |user| '<b>Maintenance tonight</b>' }
    d.frame 'Report', url: '/report.html'
    d.scaffold 'Recent activity', model: 'VueScaffold::Audit'
    d.component('Weather', 'my-weather') { |user| { city: 'Vancouver' } }
  end
end
```

| Widget | Shows |
| --- | --- |
| `values` | label/value pairs from a hash |
| `table` | rows (arrays, or hashes keyed by column) under `columns:` |
| `text` | preformatted text |
| `html` | trusted HTML |
| `frame` | a page in an iframe |
| `scaffold` | a model's list, with its context menu; shown only to users who may list the model |
| `component` | your own Vue component, registered with `setup(app)` (see [The Vue client](#the-vue-client)); it receives `data` and `widget` props |

**Options:**

- `area`: `:left`, `:main` (the default) or `:right`. A side panel appears
  only when it holds a widget the user can see.
- `order`.
- `refresh`: seconds between reloads of that widget.
- `admin: true`: admins only.
- `if: ->(user) { ... }`: show the widget only to some users.
- `id`: the default is the parameterized title.

Blocks run only for users who see the widget. A block that raises shows its
error inside its own widget, and the other widgets still load. On phones
the widgets stack.

---

## Translations

Labels come from Rails I18n. The gem ships its own keys
(`config/locales/{scaffold,security,audit,serialization}.yml`), and your
model labels use the usual `activerecord.models` / `activerecord.attributes`
keys.

In addition, translations live in the database:

- locale files are imported into `admin.translations`;
- the **Languages** and **Translations** screens let translators edit them,
  and edits override the files;
- every missing key a page looks up is recorded so it can be translated. Until
  then it falls back to the default locale, and finally renders as `:full.key`.

`/admin/translations/download` (under the mount path) exports a language as a
YAML file.

**Model names, singular and plural.** Screen titles and messages ("Displaying
projects 1-25 of 40", "Expunged 3 tasks") use `activerecord.models.<model>.one`
and `.other`. Without them Rails would say "project" for any count; the gem
falls back to the pluralized name instead (`VueScaffold.human_model_name(Project,
count: 2)` → "Projects"), using the locale's inflections. The missing keys are
recorded with those values, so translators see `one` and `other` to correct.

Conventions the configuration uses: `selects.<model>.<column>.<value>` for
select labels given as Symbols, `descriptions.<model>.<key>` for column
descriptions, and `placeholders.<model>.<column>` for input placeholders.

---

## Live updates

When a scaffolded record is created, updated or deleted, every browser that
shows that model gets a small signal: model, id and action. The browser then
re-requests what it shows, through its own permissions. Signals never carry
field values. The parent of a changed record gets a `related` signal, so
counts and nested lists stay current, and a user whose permissions change is
told to reload.

A browser ignores the signals of its own changes (it already shows them),
except `related`: adding a note in a record's nested list updates the Notes
count in the record's row right away. The row is re-read alone (its counts,
not the whole list), once for a burst of signals such as a batch delete.

This happens automatically for every scaffolded model, in `after_commit`. It
works in one process with the `async` adapter. With several app servers, use
a shared ActionCable adapter (Redis or Solid Cable).

---

## Accessibility

The screens work with a keyboard and a screen reader:

- Every form field's label is tied to it (`<label for>`), and its help or
  error line is read with it (`aria-describedby`); a field in error is
  marked `aria-invalid`, a required one `aria-required`. Fields of several
  parts (a range's from and to, a duration, an array's items, a file) are
  groups named by their label, each part named too ("Ages: From", "Tags 2").
- Selects open with Enter, Space or the arrow keys, move with the arrows,
  pick with Enter and close with Escape (a combobox and its listbox).
- An array's items move with their grip's arrow keys, as by dragging.
- Context menus are menus: the arrows (Home, End) go from item to item,
  Enter or Space choose one, Escape closes the menu.
- Dialogs are modal: the focus moves into them and back when they close,
  Tab stays inside, Escape closes them. Popped-out windows are named by
  their title.
- Icon-only buttons have names (Close, Remove, Minimize, ...).

A column hook's custom input (`ui` of your own) takes the same care: give
its control `:id="field_id"` with the gem's input mixin
(`frontend/a11y.js`), or an `aria-label`.

## Color themes

The screens come in six color themes: **blue** (the default), **gold**,
**graphite** (charcoal, neutral), **forest** (deep green), **burgundy**
(wine) and **dark**. Drop any from `config.themes` to stop offering it.

**Dark** goes further than the others: besides the theme colors it turns the
page, lists, panels, forms, dialogs, menus, the help, the editor and the
dashboard dark (`--vs-dark-*` colors and overrides in the gem's stylesheet).
An app's own components with light colors written in need their own
`[data-vs-theme="dark"]` rules.
The theme colors the navbar, pop-out windows, menu headers, the status bar's
minimized windows, links and focus outlines, the link and info buttons, the
striping of lists (nested lists alternate two more colors by depth) and the
page background. Forms and messages keep their neutral colors.

- The `site_theme` setting (Configurations) is the theme for everyone, signed
  in or not. Open pages follow a change at once.
- Each signed-in user can choose their own in their user menu (the navbar's
  last entry): **Theme**, then a theme, or *Site default* to follow the site
  again. The choice is kept in their preferences, follows them to any
  browser, and applies at once. Choosing one writes no audit entry.

The layout's `<html data-vs-theme="<%= vue_scaffold_theme %>">` gives the
first paint the right colors; the install generator writes it.

**Your own theme.** A theme is a set of CSS variables under
`[data-vs-theme="name"]`. Define yours in your stylesheet and add its name:

```scss
[data-vs-theme="teal"] {
  --vs-theme-dark: #0F5F5C;       /* navbar and title bars: top of the gradient */
  --vs-theme: #17837F;            /* bottom of the gradient */
  --vs-theme-accent: #12706C;     /* links, focus outlines, active tabs, link/info buttons */
  --vs-theme-muted: #4F6F6D;      /* menu headers, nested list rules */
  --vs-theme-light: #D6ECEA;      /* minimized windows */
  --vs-theme-light-hover: #BFE0DD;
  --vs-theme-border: #A9CFCB;     /* editor borders */
  --vs-theme-page: #E3F4F2;       /* page background, fading to white */
  --vs-theme-link: #0F5F5C;       /* links */
  --vs-theme-row: #E8F5F3;        /* every other row of a list */
  --vs-theme-row-marked: #BFDFDB; /* ... when marked */
  --vs-theme-nested-odd: #F3F0E4;  /* nested lists, by depth: the first level */
  --vs-theme-nested-odd-marked: #DDD6BC;
  --vs-theme-nested-even: #ECEAF5; /* the second level */
  --vs-theme-nested-even-marked: #CDC8E3;
  --vs-theme-panel-odd: #E6E0C9;   /* nested views and panels, by depth */
  --vs-theme-panel-even: #DCD8EE;
  --vs-theme-menu-top: #17837F;    /* the navbar's dropdown menus */
  --vs-theme-menu-bottom: #2A9A95;
  --vs-theme-menu-border: #0F5F5C;
  --vs-theme-menu-hover: #4F7F7C;
  --vs-theme-on: #FFFFFF;          /* text and icons on the navbar, its menus and title bars */
  --vs-theme-on-shadow: 1px 1px 3px #000;
  --vs-theme-on-hover: #D6F5F2;    /* a navbar link under the mouse */
  --vs-theme-phone-menu: #E8F5F3;  /* the navbar's menu on phones */
  --vs-theme-close: #17837F;       /* close and pop-out buttons of nested lists and panels */
  --vs-theme-close-hover: #0F5F5C;
  --vs-theme-button: #12706C;      /* primary buttons (optional: the accent otherwise) */
}
```

```ruby
config.themes = %w[blue gold graphite forest burgundy teal]   # offered in the user menu, accepted by site_theme
```

Name a theme's menu entry with the translation `scaffold.themes.<name>`
(otherwise its name is used).

### Background image per theme

The background image (behind every screen, and on the help's home page) is
the CSS variable `--vs-background-image`, set in your own stylesheet. The
gem ships no image: without the variable there is none.

Set it on `:root` for every theme, and override it for the themes that need
another image, or none:

```scss
// app/frontend/stylesheets/application.scss (imported by your entry point)
:root                      { --vs-background-image: url('../images/logo.png'); }      /* fallback: every theme */
[data-vs-theme="dark"]     { --vs-background-image: url('../images/logo-dark.png'); } /* an image made for dark */
[data-vs-theme="graphite"] { --vs-background-image: none; }                           /* no image */
```

- A theme without a rule of its own shows the `:root` image.
- Switching themes swaps the image at once (no reload).
- Paths are relative to the stylesheet: Vite bundles each image with a
  fingerprinted name, so browsers cache it and see a new one after a deploy.
- The image is drawn faintly: at 20% opacity behind the screens (3% in
  dark), 40% on the help's home page (6% in dark). An image made for a dark
  background usually reads better in dark than the light one.

---

## The Vue client

```js
import { mountVueScaffold } from 'vue_scaffold'

mountVueScaffold({
  cablePath: '/admin/ws',           // default: config.cable_path (the page's vs-cable meta tag)
  actions: { ... },                 // client actions (see Custom actions)
  setup(app) {                      // register components, plugins, directives
    app.component('my-weather', MyWeather)
  }
})
```

Lower-level exports: `createVueScaffold(options)` (the app without mounting),
`createCableTransport`, `legacyParamsSerializer`, and `App`.

Inside components, the globals `$http` (axios over the socket), `$i18n`,
`$dialog`, `$actions` and `$cable` are available.

Mouse, keyboard and touch:

- right-click or double-click a row for its menu; on touch screens, the
  row's ⋮ button or a long-press. The list's own menu is the ⋮ in its title;
- click a column header to sort by it, Shift+click to add it to the sort, and
  right-click it for the Columns menu (hide, show and reorder columns: see
  [Which columns appear where](#which-columns-appear-where));
- the list's menu also has **Columns...** and **Sort...**, for screens
  without headers to click (phones) or a Shift key (touch screens);
- `Ctrl/Cmd+S` saves an open form;
- the form's buttons stay in view while scrolling.

**On phones**, lists become cards showing every list column. The list's
title (with its menu), its text search and a bar with **Select all** and a
sort control stay pinned at the top while the cards scroll, so marked cards
far down the list can be acted on without scrolling back. The sort bar has a
column and a direction for quick sorting. Its **Sort by** opens the sort
menu (also **Sort...** in the list's menu, on every screen): several
columns, each A-Z or Z-A. Tapping a column cycles it A-Z, Z-A, off; its
arrows move it up or down the order; **Default sorting** goes back to the
model's `sorting:`. The default order (also what's left when every column
is turned off) is marked "default" in the menu: the first column chosen then
replaces it, so any column can be first, and tapping a default column flips
its direction. The list re-sorts at each change, and the menu stays open.

**Pop-out windows.** Nested lists and forms (a row's list, show, edit, new)
open in windows, and Restore puts one back into its row. With the
Configuration setting `panel_popout` set to `false` they open in their row
instead; a change reaches open pages at once. Either way, every nested form
and nested list in a row has a pop-out button next to its close button. It
moves the form or list into a window, keeping anything typed in it and the
list's page and search. The row then shows again and can open another
nested form or list, so several windows can come from one row (a group's
memberships and its permissions), or from different rows.

Windows can be moved and resized, so two can sit side by side for
comparing. A new window opens in the middle of the screen, wide enough for
all of a list's columns. It can take the full width of the screen, but never
covers the navbar or the status bar. Opening something that is already in a
window (the same list or form of the same record) brings that window to the
front instead of opening it again. Its title names the record it belongs to,
e.g. "Permission — Administrators (Groups)". A list's window has the list's
menu (⋮) at the left of its title bar, and every window has three buttons on
the right:

- minimize: the window goes to a line above the status bar; click it there to
  bring the window back;
- restore: the form or list goes back into its row. A row shows one nested
  form or list, so restoring replaces whatever the row has open. Restore is
  disabled while the row is not on the page (another page, a search);
- close: the same as closing it in the list.

Windows belong to the list they came from. Going to another screen closes
them.

On screens narrower than 1024 pixels (phones, tablets), a window fills the
area between the navbar and the status bar, with nothing to drag or resize.
A list in it keeps its title, search and sort bar pinned at the top while
its rows scroll, like the page's own list; a list left in its row scrolls
along with the page. When the screen gets narrower, open windows fill the
area; wider again, they become windows of their own size.

---

## Configuration reference

```ruby
VueScaffold.configure do |config|
  config.layout = 'scaffold'                    # layout of the page shell (default 'application')
  config.parent_controller = 'ApplicationController'
  config.parent_mailer = 'ActionMailer::Base'
  config.cache = MyCache                        # responds to fetch(*keys) { } and clear (default: in-process)
  config.cache_version = -> { MyTranslations.timestamp }  # rebuild cached configs when it changes
  config.logger = Rails.logger
  config.ip2location = ->(ip) { 'City, Region (CC)' }      # nil when unknown (see IP locations)
  config.sso = VueScaffold::SSO::OpenIDConnect.new(issuer: '...', client_id: '...', client_secret: '...') # see Single sign-on
  config.sso_email_claim = 'email'              # the claim that matches users (or a list, first present)
  config.sso_signup = false                     # create users for unknown emails at single sign-on
  config.sso_user = ->(claims, request) { }     # your own rule: the user to sign in, or nil
  config.mount_path = '/admin'                  # where the gem's screens live (see Mount path; set outside to_prepare)
  config.cable_path = '/admin/ws'               # where the client's WebSocket connects (default: <mount path>/ws)
  config.allowed_origins = [ 'https://admin.example.com' ] # extra origins allowed to POST/PUT/DELETE
  config.sync_menus = true                      # create/restore declared menus at boot
  config.permissions = %w[archive publish]      # your own permission names, offered on the Permissions screen
  config.themes = %w[blue gold graphite forest burgundy dark] # color themes users choose from (the default; see Color themes)
  config.alias_user = 'User'                    # User as a name for VueScaffold::User (see Integrating an app with existing users)
  config.status_report = ->(controller, format) { 'OK' }   # GET /admin?stat: a status text for monitoring
  config.dashboard { |d| ... }                  # see Dashboard
end
```

**Model class methods you can define:**

| Method | Purpose |
| --- | --- |
| `vs_config` | the configuration hash |
| `vs_path` | the model's URL path (default `model_name.collection`, e.g. `billing/invoices`) |
| `vs_http_actions` | actions served over HTTP only |
| `vs_list_scope(nesting:, params:)` | base query for the list, before authorization |
| `vs_live_parents?` | `false` to stop `related` signals to parents |
| `<action>_authorized_for?(user, record = nil, options = {})` | authorization per action |
| `to_label(user)` | `[[id, label], ...]` for a polymorphic select of this model (see [Polymorphic associations](#polymorphic-associations)) |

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

The gem creates its own settings (the ones in the table below) with their
category, default and description on the first request, and describes any of
them that have no description. It never changes a value someone set. Call
`VueScaffold::Models::Configuration.seed!` in `db/seeds.rb` to have them in a
fresh database straight away. Settings the browser uses (`panel_popout`,
`session_reset_password_enabled`, `site_theme`) come with the page and are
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
| `session_password_minimum_length` | password policy |
| `session_reset_password_enabled` | `true` (default): users may reset a forgotten password by email; `false`: the login dialog offers no reset and reset requests are refused (e.g. a site signing in by single sign-on only) |
| `session_reset_password_expiry` | how long a reset link is valid |
| `site_email`, `site_host` | sender address and host used in emails |
| `panel_popout` | `true` (default): nested lists and forms open in pop-out windows (filling the screen on phones and tablets); `false`: in their row (see The Vue client) |
| `site_theme` | `blue` (default), `gold`, `graphite`, `forest`, `burgundy`, `dark`, or a theme your app adds: the color theme for everyone who hasn't chosen their own (see Color themes) |
| `serialization_encryption_key` | encrypts exports when set; an import needs the key the file was exported with (see Export and import) |

---

## Platform models reference

All are the gem's own classes (`VueScaffold::<Name>`), with their tables in
the schema `admin`; the behaviour is in the matching `VueScaffold::Models::*`
module.

| Model | What it holds |
| --- | --- |
| `VueScaffold::User` | login, name, email, password, `admin`, `enabled`, `immutable` (a service account only site admins see and change; see [Authentication](#authentication)), `force_password_change`, tokens |
| `VueScaffold::Group` | a tree of groups (`parent_id`) |
| `VueScaffold::Membership` | user ↔ group, `role` (0 member, 1 manager, 2 admin) |
| `VueScaffold::Permission` | group grants (see Authorization) |
| `VueScaffold::Session` | logins: IP address, user agent, last activity |
| `VueScaffold::Audit` | the audit trail and recycle bin |
| `VueScaffold::Comment` | comments on any record |
| `VueScaffold::Configuration` | settings (`VueScaffold::Configuration['name', default]`) |
| `VueScaffold::Language`, `VueScaffold::Translation` | database translations |
| `VueScaffold::Menu` | navigation |
| `VueScaffold::Help` | in-app help pages (a tree, shown from the Help button to holders of the `help` permission) |

`VueScaffold::NON_PERMISSIBLES` (`User`, `Group`, `Membership`, `Permission`,
`Session`, `Audit` and `Comment`, all `VueScaffold::`) use built-in rules instead of permission
records:

- group managers and admins can see users and manage their groups'
  memberships; group admins also manage subgroups, their permissions and
  users; immutable users are left out (site admins only);
- members see the active users of their own groups;
- users in at least one group see every session but immutable users', read
  only (logging out only their own); admins see and log out any;
- audits and comments follow what the user can read.

---

## Rake tasks

| Task | Purpose |
| --- | --- |
| `bin/rails db:migrate` | runs the gem's migration with yours |
| `bin/rails generate vue_scaffold:install` | sets an app up (see [Installation](#installation)) |
| `bin/rails vue_scaffold:admin` | creates the first admin, the default language and the declared menus |
| `bin/rails vue_scaffold:delegation:check` | lists child group permissions that exceed their parent group |
| `bin/rails vue_scaffold:sessions:cleanup` | deletes expired sessions (what `VueScaffold::SessionsCleanupJob` does daily) |
| `bin/rails vue_scaffold:audits:partitions` | creates the audit trail's partitions for this month and the next ones, and lists them |

---

## Testing your app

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
database (`vue_scaffold_test`) on every run, as CI does:

```sh
cd vue_scaffold               # the gem's checkout
bundle install
DB_HOST=... DB_USERNAME=... DB_PASSWORD=... bin/test                 # everything
DB_HOST=... bin/test test/integration/mixed_authorization_test.rb   # one file
```

They cover the gem's features through the dummy app: list, show, forms,
search, nested lists, batch and custom actions, notes and replies, the
recycle bin, export and import, the audit trail (visibility, partitions,
`__vs_data__`), authorization modes (public, private, mixed), custom
permissions, group roles and delegation, sign-in, password reset, one-time
passwords and single sign-on, the WebSocket channel and live updates, menus,
configurations, the install generator, and the README's examples, which they
run as written.

GitHub Actions (`.github/workflows/ci.yml`) runs them on every push to
`main` and every pull request, on Ruby 3.3 and 3.4 with PostgreSQL 16, 17
and 18, so both UUIDv7 paths are tested: the built-in `uuidv7()` and the
gem's `admin.vs_uuidv7()`. The client's tests (below) run in a job of their
own. A failing test shows as an annotation on the run's summary page. Tables a test creates take their id default from
`VueScaffold::AuditPartitions.uuidv7_sql`, never a hard-coded `uuidv7()`.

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
| `scaffold :public and :private exclude each other` | pick one (`:public`: everyone; `:private`: the model's own rules) |
| `a public model (scaffold :public) must not include VueScaffold::Authorizable` | remove the include, or drop `:public` |
| A `:private` model is only usable by admins | it defines no rules (`authorized_query` / `authorized_for?`): see [Your own authorization](#your-own-authorization-scaffold-private) |
| A `:private` model's recycle bin is empty for non-admins | define `self.recycle_scope(user, audits, permission)` |
| The page loads but shows "not logged in" | the WebSocket can't connect: check that the routes draw `vue_scaffold` (it mounts the socket at `config.cable_path`), the cable adapter, and `config.action_cable.allowed_request_origins` in production |
| POST/PUT/DELETE over HTTP answer 403 | the Origin check: the request didn't come from your site; add trusted origins to `config.allowed_origins` |
| Client changes don't show up | add the gem's `frontend/**/*` to `watchAdditionalPaths` in `config/vite.json` |
| Single sign-on says it failed | the server can't reach the issuer URL, the redirect URI registered with the provider differs from the one used, or the scope asks for something the provider doesn't offer; details in `config.logger` (debug) |
| Single sign-on says no account uses this login | no user has the email in the claim used: check `sso_email_claim`, or allow `sso_signup` |
| Labels show as `:activerecord.attributes...` | the key is missing in every locale: add it to a locale file or translate it on the Translations screen |

---

## License

vue_scaffold is released under the [MIT License](MIT-LICENSE).
