# Changelog

All notable changes to vue_scaffold are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.1.0] - Unreleased

The first release.

### Added

- **Screens from models.** `scaffold` and `vs_config` give a model list,
  search, show, create, edit, delete and batch-edit screens, addressed by
  model path (`/projects`, `/billing/invoices`) instead of routes. Includes
  form groups, column options, column hooks for computed values and custom
  inputs, and custom member, collection and client-side actions.
- **Associations.** `belongs_to` columns become selects and links, and
  `has_many` columns become counts that open nested lists. Polymorphic
  associations get a type picker.
- **ActionCable transport.** The Vue 3 client talks to the server over one
  WebSocket. Every command re-checks the user, the session and the
  permissions. Uploads, downloads and links in emails stay on HTTP.
- **Live updates.** Changes are pushed to open screens, including association
  counts and the parent rows of nested lists.
- **Authorization.** Groups (a tree), memberships with member, manager and
  admin roles, and permissions per model with self and descendants scopes.
  Also: the app's own rules (`scaffold :private`), public models, delegation
  through associations, and simulating another user.
- **Audit trail and recycle bin.** Every change is recorded with the
  operator, IP address and location. Deleted records, along with their
  audited associations, can be recovered, and any earlier version of a record
  can be restored, with a preview and a lock check. Columns declared in
  `secrets:` are never written to the trail.
- **Mount path.** The gem's screens, login and page shell live under
  `config.mount_path` (`/admin` by default, after the optional locale:
  `/en/admin/projects`), leaving the site's root to the app. Routes are
  drawn with one `vue_scaffold do ... end` block, which also mounts the
  WebSocket at `config.cable_path` (`/admin/ws`); the client reads it from
  the page.
- **API sign-in with API tokens** (`VueScaffold::ApiAuthentication`) for an
  app's API controllers: the login and token in headers, an operator name in
  the audit trail, wrong tokens audited and locking the login for API use.
- **Turning off password reset.** The `session_reset_password_enabled`
  setting hides the login dialog's reset link and refuses reset requests.
- **Site-wide permissions `dashboard` and `help`** (no model or record):
  the dashboard and help show only to groups given them, and site admins.
- **The Notes column follows the comment permission:** it shows only to
  users who may comment in the model.
- **Immutable users** (service accounts): site admins mark them on the Users
  screen; nobody else sees, changes or groups them, they can't reset their
  password, and their sessions never time out or lock.
- **Dates and times** use the browser's own pickers in forms (date, time,
  or date and time by column type); date-times are picked, shown and
  searched in the user's local time, dates and times of day never shifted.
- **Files in columns.** A `bytea` column, or a `text` column declared
  `form_ui: :file` (base64), holds a file: chosen in forms (size and kind
  checked, images previewed), listed by name and size without loading it,
  downloaded over HTTP with the record's and column's read permission.
  Its name, type and size are kept in `__vs_data__`, which every model with
  a file column gets. `config.attachment_max_size` caps every column; a column's
  `max_size` can only lower it. The audit trail and exports keep `bytea` in
  base64 (and exports the files' entries of `__vs_data__`), so restores, the
  recycle bin and imports bring files back with their names and types.
- **Documentation in pages.** The README keeps the introduction,
  installation and first screen; the rest is in `docs/` (screens, column
  types, files, authentication, authorization, audit, actions, client,
  reference), with a column-types-at-a-glance table.
- **Accessibility.** Labels tied to their fields, errors and help read with
  them (`aria-describedby`, `aria-invalid`, `aria-required`), multi-part
  fields as named groups; selects, context menus and dialogs usable from the
  keyboard (arrows, Enter, Escape; modal dialogs keep the focus and give it
  back); array items move with the arrow keys; icon-only buttons named.
- **JSON editor.** A `json`/`jsonb` column listed in the config gets
  `form_ui: :json`: pretty-printed text checked as typed, parsed on save
  (invalid JSON refused), compact in lists, searched as its text. Still
  left out of default forms.
- **Search for ranges, arrays and files.** Ranges: contains a value,
  overlaps a span. Arrays: has an item (of its type), or text in its items.
  Files: has a file, or none.
- **Limits from the schema.** `varchar(n)` lengths, `decimal(p,s)` digits
  and integer types' ranges are input limits, checked as typed and on save
  (with `maxlength`/`minimum`/`maximum` options), never a database error.
  Decimal output shows its column's decimal places.
- **Database rules as messages.** Unique indexes, foreign keys (missing, or
  still used on delete), not-null, check and exclusion constraints come back
  as messages on the field or for the form (a dialog), in edits, batch edits
  and deletes; each save runs in a savepoint.
- **Typed array items.** Date, time and date-time arrays get pickers per
  item, PostgreSQL enum arrays selects of their values, `inet[]`/`uuid[]`/...
  their format checks; items are checked on save too.
- **Ranges.** Range columns are edited as from/to (either open), shown as
  "1 – 10", "from 5", "until 10"; the audit trail and exports keep them as
  PostgreSQL's text (they were kept as Ruby's "1...11", which read back
  wrong).
- **Files over HTTP.** `<record path>/attachment?column=` downloads (GET),
  uploads (POST/PUT, multipart or base64 JSON) and removes (DELETE) a
  record's file for the app's own pages and programs, signed in by the
  session or an API token, with the record's and column's permissions,
  audited like an edit; `redirect_to` for plain HTML forms. Helpers:
  `Attachments.url`/`read`/`assign` (uploaded files too) and the view
  helpers `vs_attachment_url`/`vs_attachment`. Served as the screens are:
  the model's rules (admins only without rules), the record's and column's
  permissions, columns the screens show (or `options: { http: true }`);
  oversized requests are refused (413) before their body is read. Large
  uncompressed `bytea` files stream in 1 MB pieces. `public: true` on them makes
  a signed link visitors download from (that record's column only; optional
  expiry), carrying the file's random link secret (`__vs_data__`, made for
  the first public link); `Attachments.reset_public_links` ends every link
  given out for a file.
- **PostgreSQL types.** `timestamptz` is a date-time like `timestamp`;
  PostgreSQL enums are selects of their values; `money` is a decimal (2
  places, searched as a number); `citext` is text (in the text search too);
  `xml` is long text; `oid` an integer; `bit(n)`/`bit varying(n)` are checked
  (0s and 1s, their length). Generated columns are shown, never written.
  `json`, `hstore`, `tsvector` and geometric types are left out of default
  lists and forms, like `jsonb`. A model without a `list:` config lists its
  columns again (it listed only associations and files).
- **More column types.** Rails enums are selects of their keys (labels from
  translations). `interval` columns, and integer columns set to `form_ui:
  :duration`, are edited in hours, minutes and seconds and saved as seconds.
  `inet`, `cidr`, `macaddr` and `uuid` values, and string columns with
  `url: true`, `tel: true` or `color: true`, are checked as typed and on
  save; web addresses and phone numbers are links in lists, colors have a
  swatch.
- **Array columns** (PostgreSQL arrays) get a list editor in forms, one
  field per item, reordered by dragging (mouse or touch), and show as tags.
- **Sorting by several columns on touch screens.** A sort menu (the phone
  sort bar's Sort by, or Sort... in the list's menu) orders several columns,
  each A-Z or Z-A, like Shift+click on desktop.
- **Hiding and ordering list columns.** Each user can hide list columns and
  drag them into their own order from the Columns menu, kept in their
  preferences per model.
- **Comments** on any record.
- **Export and import** of records with their associations, optionally
  encrypted.
- **Users, login and sessions** (`VueScaffold::User`): password login with
  lockout, password reset by email, one-time passwords (TOTP), API tokens,
  sessions listed and closed live, and `VueScaffold::SessionsCleanupJob`.
- **Single sign-on** with any OpenID Connect provider.
- **Integrating an app with existing users:** a migration guide into
  `admin.users`, and `config.alias_user` to keep the `User` name.
- **IP locations** through an IP2Location lookup the app plugs in
  (`config.ip2location`).
- **Menus, a dashboard, in-app help pages and database translations,** each
  edited on its own screen.
- **Color themes:** blue, gold, graphite, forest, burgundy and dark. There is
  a site default (`site_theme`), each user can choose their own, apps can
  add themes in CSS, and each theme can have its own background image.
- **Pop-out windows** for nested lists and forms on desktop. They resize to
  fit their content.
- **An install generator** that sets up an app in one step: the
  initializer, session store, controller and cable connection, routes,
  layout, client entry point, Vite config and npm packages.
- **Platform models in the gem's namespace** (`VueScaffold::User`, `Group`,
  `Membership`, `Permission`, `Session`, `Audit`, `Comment`, `Configuration`,
  `Language`, `Translation`, `Menu`, `Help`), with their tables in the `admin`
  PostgreSQL schema and UUIDv7 primary keys.

### Requirements

- Ruby 3.3+, Rails 8.1+, PostgreSQL.

[Unreleased]: https://github.com/vtt/vue_scaffold/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/vtt/vue_scaffold/releases/tag/v0.1.0
