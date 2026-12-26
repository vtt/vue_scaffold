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
  with lockout, password reset by email, one-time passwords (TOTP), passkeys
  (WebAuthn), single sign-on with any OpenID Connect provider, and API tokens
  for an app's API.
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

In this README:

1. [How it works](#how-it-works)
2. [Requirements](#requirements)
3. [Installation](#installation)
4. [Your first screen](#your-first-screen)

The rest of the documentation, in [docs/](docs/):

- [Screens: model configuration](docs/screens.md): What a model's `vs_config` sets up: which columns appear where, actions, form groups, column options, column hooks and associations.
- [Column types](docs/column-types.md): The input, output and search of each column type, the limits the schema gives, and what the database's own rules turn into.
- [Files](docs/files.md): Files kept in a record's own row (`bytea`, or `text` in base64): forms, lists, downloads, the HTTP API, public links.
- [Authentication](docs/authentication.md): Sessions, password reset, API tokens, passkeys, single sign-on, and apps that already have users.
- [Authorization](docs/authorization.md): Groups, memberships and permissions; visitors (the Anonymous group); private and mixed models; delegation.
- [Audit trail, comments, export and import](docs/audit.md): The audit trail and recycle bin, IP locations, comments on records, and export/import.
- [Actions, menus and the dashboard](docs/actions.md): Custom actions (with a worked example), actions that stay on HTTP, menus and the dashboard.
- [Alerts](docs/alerts.md): Your app's own alerts (optional): checks and events, kinds, emails, the Alerts page and the health URL.
- [The client](docs/client.md): Translations, live updates, accessibility, color themes and the Vue client.
- [Reference](docs/reference.md): Configuration, platform models, rake tasks, testing your app and troubleshooting.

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
- PostgreSQL 18+ (the gem's migration refuses an older server). The gem's
  tables live in the schema `admin`. Primary keys are time-ordered UUIDv7,
  which keep indexes compact as tables grow: PostgreSQL's `uuidv7()`. To give
  an app's own tables the same defaults: `ALTER TABLE ... ALTER COLUMN id SET
  DEFAULT uuidv7()` (only the default changes; existing ids stay).
- **`db/structure.sql`, not `db/schema.rb`** (`config.active_record.schema_format
  = :sql`, which the generator sets): `db/schema.rb` leaves out the `admin`
  schema, so a test database (or `db:schema:load`)
  built from it would have none of the gem's tables.
- ActionCable: the `async` adapter in development, and a multi-process
  adapter (Redis, or Rails 8's Solid Cable) in production.
- A JavaScript build with Vite (`vite_rails`) and npm.
- Every scaffolded model needs a UUID or integer `id`. Models with an audit
  trail need nothing more: the gem adds its own column to their table (see
  [Audit trail](docs/audit.md#audit-trail-and-recycle-bin)). An integer `lock_version`
  column is optional; with it, edits are protected against overwriting
  someone else's change.

---

## Installation

Adding the gem to an app that already has users (a `users` table, Devise,
`has_secure_password`)? Install as below, then follow
[Integrating an app with existing users](docs/authentication.md#integrating-an-app-with-existing-users)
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
bin/rails generate vue_scaffold:install   # initializer, routes, layout, client, Vite, npm install
bin/rails db:create db:migrate            # the platform tables (schema "admin"), and db/structure.sql
bin/rails vue_scaffold:admin              # the first admin; prints its password
bin/rails server
```

Open `/admin` (the gem's mount path) and log in as `admin`. The dashboard and
the Security, Maintenance and Administrator menus are there. Next, give one of your models a screen:
see [Your first screen](#your-first-screen).

The generator is safe to run again: it skips what is already done, and it
never overwrites a file the app already has (its initializer, layout and
entry point are created once); where it can't add a line itself, it tells
you what to add.
**After upgrading the gem** (`bundle update vue_scaffold`), run it again
when the client needs a package your app hasn't installed (the Vite build
says which): it adds the gem's peer dependencies to `package.json` and runs
`npm install`. The client itself always comes from the gem Bundler
installed, so nothing else follows an upgrade.
Options: `--skip-frontend` (no layout, entry point, package.json or Vite
changes) and `--skip-npm`. If `vite_rails` isn't set up yet, the generator
runs `vite install` first.

`vue_scaffold:admin` takes `LOGIN`, `EMAIL`, `NAME` and `PASSWORD` from the
environment (defaults: `admin`, `admin@example.com`, `Administrator`, and a
random password). It also creates the default language and the menus your
models declare.

### Manual installation (what the generator does)

Follow these steps to install by hand, or to see what the generator changed.

#### 1. Add the gem and its client's packages

```ruby
# Gemfile
gem 'vue_scaffold', git: '<repository URL>'   # or path: 'vendor/vue_scaffold', or a gem server
```

The gem brings `vite_rails`, `activerecord-session_store`,
`activerecord-import`, `bcrypt`, `jwt` and `rotp` with it.

The client (`frontend/`) comes from the gem itself, wherever Bundler put it
(`config/vite.rb`, step 6), so it isn't an npm package of your app. Its own
imports are: add them (the gem's `peerDependencies`) to your
`package.json`:

```jsonc
{
  "dependencies": {
    "vue": "^3.5.0",
    "axios": "^1.13.0",
    "@rails/actioncable": "^8.1.0",
    "bulma": "^0.9.4",
    "@fortawesome/fontawesome-free": "^5.15.4",
    "qrious": "^4.0.2",
    "dompurify": "^3.2.0"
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
[Authentication](docs/authentication.md#authentication)):

```ruby
class Api::V1::BaseController < ApplicationController
  skip_origin_check            # or: skip_origin_check only: :create
end
```

The gem's own controllers (sign-in, logout, export and import, files)
include the check themselves, whatever your base controller does; requests
signed in with an API token skip it there.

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
<html data-vs-theme="<%= vue_scaffold_theme %>">
  <head>
    <title><%= VueScaffold.site_title %></title>
    <meta name="viewport" content="initial-scale=1.0, maximum-scale=1.0, minimum-scale=1.0, user-scalable=no" />
    <meta charset="utf-8">
    <%= vs_favicon_tags %>                                        <%# the site's icon: site_icon setting, else config.favicon %>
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

The client comes from the gem itself, wherever Bundler installed it (a
version, a git revision, or your checkout through `bundle config
local.vue_scaffold`), not from npm. vite_ruby loads `config/vite.rb` before
running Vite; it passes the gem's path on (and watches the client, so
vite_ruby's autoBuild rebuilds when it changes):

```ruby
# config/vite.rb
require 'vue_scaffold/vite'
VueScaffold::Vite.configure
```

`vite.config` (or `vite.config.mts`) loads the gem's Vite plugin from that
path. It resolves `vue_scaffold` and `vue_scaffold/<file>` to the gem's
`frontend/`, and the client's own imports (its `peerDependencies`: Vue,
Bulma, Font Awesome, ...) from your app's `node_modules`, one copy:

```js
import { pathToFileURL } from 'node:url'
const { default: vueScaffold } = await import(pathToFileURL(`${process.env.VUE_SCAFFOLD_PATH}/vite-plugin.mjs`).href)

export default defineConfig({
  plugins: [ RubyPlugin(), vue(), vueScaffold() ]
})
```

`package.json` lists those packages (not `vue_scaffold` itself); the build
stops, naming them, when one is missing (after a gem upgrade that needs a
new one: run the install generator again, then `npm install`). The install
generator writes all three. Nothing depends on where the gem is, so every
build is the same: development, CI, a Capistrano or container deploy.

Branding: set a background image in your stylesheet with
`:root { --vs-background-image: url('../images/logo.png'); }`. Each color
theme can have its own (see [Background image per theme](docs/client.md#background-image-per-theme)).

Give the layout's `<html>` the color theme, so the page has the right colors
before the client starts (see [Color themes](docs/client.md#color-themes)):
`<html data-vs-theme="<%= vue_scaffold_theme %>">`.

#### 7. Initializer

```ruby
# config/initializers/vue_scaffold.rb
Rails.application.config.to_prepare do
  VueScaffold.configure do |config|
    config.layout = 'scaffold'                          # the layout from step 6
    config.favicon = '/icon.png'                        # the site's icon (Rails 8's public/icon.png); admins can change it (site_icon)
    config.logo = '/logo.svg'                           # optional: the site's logo on the sign-in screens and navbar (site_logo); SVG, or a PNG of ~440×128
    config.parent_mailer = 'ApplicationMailer'
    config.ip2location = ->(ip) { IpLocation.lookup(ip) } # optional: see IP locations
  end
end
```

`to_prepare` re-runs the block when code reloads in development, so lambdas
that reference your app's classes stay current. A change to the initializer
itself takes a server restart. All options are listed in the
[Configuration reference](docs/reference.md#configuration-reference).

#### 8. Create the first admin

```sh
bin/rails db:migrate
bin/rails vue_scaffold:admin    # or LOGIN=... EMAIL=... PASSWORD=... bin/rails vue_scaffold:admin
```

Start the server (`bin/dev` or `bin/rails server`), open `/admin`, and log in.
Admins (`user.admin = true`) can do everything; other users can do nothing
with your models until you grant them permissions (see
[Authorization](docs/authorization.md#authorization)).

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
                                      # (:private: your own authorization; visitors: grants to the Anonymous group)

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
  project (`:commenting`, see [Comments](docs/audit.md#comments));
- with `include VueScaffold::Serializable`, also **Export** and **Import**
  (see [Export and import](docs/audit.md#export-and-import)).

Everything not given is derived from the table: labels from the model's
translations (`human_attribute_name`), inputs from column types, required
fields from `NOT NULL`, uniqueness from unique indexes, and select boxes for
`belongs_to` associations.

## License

vue_scaffold is released under the [MIT License](MIT-LICENSE).
