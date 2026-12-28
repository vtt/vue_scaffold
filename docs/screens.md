# Screens: model configuration

What a model's `vs_config` sets up: which columns appear where, actions, form groups, column options, column hooks and associations. Back to the [README](../README.md).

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
| `search.columns` | list columns that have a `search_sql` (or a [search hook](#searching-in-ruby-vs_search_column)) |
| `search.text` | string, `citext` and text columns among the list columns (searched by the text box) |
| `search.optional_columns` | none; extra fields a user can add to the advanced search |

A name in a column list doesn't have to be a database column. Associations
(`:tasks`, `:owner`) and **virtual columns** (any name with a
[column hook](#column-hooks-computed-values-and-custom-inputs)) work too.

`scaffold :auditing` appends `audits`, `updated_by` and `updated_at` to the
list and show views; `:commenting` appends a `notes` column, labeled Notes (see
[Comments](audit.md#comments)).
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

**Columns hidden by default.** `list: { hidden: [ :ipv6 ] }` hides those list
columns for everyone who hasn't chosen for themselves; they're still in the
Columns menu to tick on. Until a person changes anything there, the list,
the recycle bin and Download CSV treat them as that person's hidden columns
(sent as `preferences`; the rows still carry them, the client hides them).
Once they change the columns, their choice wins: **Show all columns**, or
ticking the last one on, is saved as none hidden (an empty list, kept), so
the default doesn't come back. Saving only an order leaves the default in
force, so changing it later still reaches them. Each name must be one of the
list's columns, and not all of them (an error when the config loads); for a
person who can't see some of them, those they can see, and never every one.

```ruby
def self.vs_config
  { list: { columns: [ :name, :ipv4, :ipv6, :location ], hidden: [ :ipv6 ] } }
end
```

### Built-in actions

`create`, `list`, `update`, `delete` and `show` are always there. Turn one off
with `actions: { delete: false }`, or override parts of it:
`actions: { delete: { confirm: false, label: 'Remove' } }`. Turn off row
marking with `actions: { mark: false }`.

### Downloading a list as CSV (`list: { csv: true }`)

A model that asks for it gets **Download CSV** in its list's menu: the list
as a spreadsheet, as it stands, for people to read or count in a
spreadsheet program. (Not to be confused with **Export** and **Import**,
the backup of whole records for restoring them: see
[Export and import](audit.md#export-and-import).) Off unless the model turns
it on:

```ruby
def self.vs_config
  { list: { columns: [ :name, :server, :expires_at ], csv: true } }
end
```

`csv: true` lets the file hold any of the list's columns. To say which, list
them instead: `csv: [ :name, :server ]`. The file then holds those alone
(of the list's columns: a name not in `list.columns` is never in it), in the
order the person sees them, less those they hid. Leave out what only makes
sense on the screen (`permissions`, `notes`, `audits`), or a column a
spreadsheet shouldn't carry around.

What the file holds:

- **The rows the person's list has, every page:** their search (the text box
  and the advanced search, the search defaults and
  [`vs_search_<column>`](#searching-in-ruby-vs_search_column) hooks
  included), their sort, the rows under the parent row of a nested list,
  through the model's rule (`authorized_query`), exactly as `GET` of the
  list would have them.
- **The columns they see, in their order:** the list's columns (or those
  of them `csv:` names) less those they hid with the Columns menu, in the
  order they dragged them into (the parent's column left out of a nested
  list, as on the screen), each readable to them (`column_readable?`);
  secrets (`secrets:`) never. A header row of the columns' labels.
- **Values as shown:** a [column hook](#column-hooks-computed-values-and-custom-inputs)'s
  `value` (an `html_safe` value as its text, without its tags), an
  association's label (empty where the person may not read the record), a
  `has_many`'s count, a choice's label, a file's name, a range as
  "from – to", an array's items joined with commas, times as
  `YYYY-MM-DD HH:MM:SS` in the browser's time zone, dates as `YYYY-MM-DD`.
- UTF-8 with a byte order mark (spreadsheets read it as UTF-8), RFC 4180
  (CRLF lines, quoted fields where needed). A cell a spreadsheet would take
  for a formula (beginning `=`, `+`, `-`, `@`, a tab or a carriage return;
  a negative number aside) gets a `'` before it.

**Large lists** are streamed as they're read, 500 rows at a time, in one
read-only snapshot of the database (no row twice, or missed, while others
write). At most `config.csv_download_limit` rows (default 100,000; `nil`: no
limit): a list longer than that gives its first ones, and the file's name
says so (`links-20261225-101500-first-100000.csv`).

**Who may download it:** whoever may read the list. The `read` permission
is all it takes (a spreadsheet of what they read on the screen anyway), and
a model's config can't ask for another (the backup's `serialize` is for
Export). Change its entry with `actions: { download_csv: { label: 'Spreadsheet',
order: 50 } }`, or turn it off with `actions: { download_csv: false }`.

**Every download is in the audit trail**, as a security entry on the model:
who downloaded, the number of rows, the file's name and the search it had
("Downloaded as CSV: 120 rows (links-20261225-101500.csv), searched:
{"text":"vpn"}"), written once the file is sent, or when a download stops
on the way, with the rows it had by then.

The download is a link the browser opens (over HTTP, like Export:
`VueScaffold::SerializationController`), `GET /<model path>/download_csv`
carrying the list's `_searching_`, `_sorting_` and `_nesting_`; the socket
answers it 405.

### Uploading a spreadsheet into a list (`list: { csv_upload: }`)

A model that asks for it gets **Upload CSV** beside Download CSV: a
spreadsheet that adds rows and changes existing ones, previewed before
anything is saved. Every row is a form save by the same person, so an upload
never does more than they could do one row at a time in the form
([design](design/csv-upload.md)).

```ruby
def self.vs_config
  { list: { csv: true, csv_upload: { columns: [ :list, :address, :name, :enabled ], key: [ :list, :address ] } } }
end
```

- `columns:` the columns a file may set (an allow-list). A column is set only
  if it's also a field of the person's form (create for new rows, update for
  existing ones) and allowed to them.
- `key:` the column(s) finding an existing row (a unique one): a match among
  the rows *their* list has is an update, none a create. Without a key, an
  upload only creates. In a nested list the parent's column comes from the
  parent row, never the file.

**The file** is Download CSV's: a header row of the list's labels (or the
columns' names), then a row each. A downloaded file, edited and uploaded,
works. UTF-8 (a byte order mark or not; a file that isn't is read as
Windows-1252), comma, semicolon or tab delimited, RFC 4180 quoting. At most
`config.csv_upload_limit` rows (10,000) and `config.csv_upload_size` bytes
(10 MB). Each header is one of:

- **set:** in `columns:` and a field of the person's form;
- **left as it is:** a column of the list they can't set (a count, a column
  outside `columns:`): shown in the preview, never written;
- **refused:** no column of the list, or one they can't read. The whole file
  is refused before any row, with a security entry in the audit trail.

**Values** as the form takes them: choices by their label or value,
booleans as true/false, yes/no, 1/0 or the person's language's words, times
in their time zone, links (`belongs_to`) by their label, found only among
the records the form's select would offer them (a label matching two is an
error, never the first of them). Download CSV's `'` before a formula is
taken off. An empty cell empties the column; to leave a column alone, leave
it out of the file. Files, JSON, ranges, durations, polymorphic links and an
app's own inputs are left as they are.

**The preview** saves every row as its form would, in a transaction rolled
back: new, changed (old → new), unchanged, or the errors, errors first.
**Upload N rows** then applies the same file (its hash checked), every row
checked again from scratch and as the preview found it (a row changed by
someone since is an error), **all or nothing**: one row failing saves none,
and the message lists the lines. Over 500 rows it applies in the background
(`VueScaffold::CsvUploadJob`), its progress and result shown as an
import's. An audit entry for the upload ("Uploaded tasks.csv: 3 created, 12
changed") holds each row's own entry.

**Who may upload:** someone signed in (never a visitor) who reads the list
and could create in it or update its rows. It has no permission of its own,
and a config can't give it one: its writes are judged as the form's create
and update. Never offered for the platform's models (users, groups,
permissions...). Change its entry with `actions: { upload_csv: { label: ... } }`,
or turn it off with `actions: { upload_csv: false }`. Over HTTP
(`POST /<model path>/upload_csv`), like Download CSV.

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
    list_label: '',                 # the list's header only ('': none, the label its hover title; an icon column); search, forms and show keep label
    description: :name_help,        # help text under the input (Symbol: translated)
    form_ui: :string,               # input used in forms
    ui: :string,                    # output used in lists and show
    search_ui: :string,             # input used in the advanced search
    css_class: 'vs-center',         # list cell class: vs-center, vs-wrap, vs-datetime, vs-tight (as narrow as its content)
    sortable: true,
    sort_sql: 'LOWER(projects.name)',
    search_sql: 'projects.name',    # SQL expression the search compares against
    required: true,                 # default: NOT NULL
    show_nested_column: true,       # keep this column when the list is nested under its parent
    options: { ... }                # passed to the input, see below
  }
}
```

Each column type's input, list output and search, and what the database's own rules turn into, are in [Column types](column-types.md); files in [Files](files.md).

**Search inputs (`search_ui`)** follow the form input. Number columns get
number operators (=, >, between, ...), dates and times get ranges, and
strings get contains/starts with/.... A date-time searched for is the user's
local time: the browser sends its time zone with each request. Set `search_ui: :select` with `options: { select: ... }`
to search by a fixed list. Set `search_ui: :duration` on an integer column that
holds seconds (a run time, a call length) to search it with hours, minutes and
seconds boxes: `1:30:00` finds 5400.

#### Searching in Ruby (`vs_search_<column>`)

For what one SQL expression can't say (the person searching: "mine", their
groups; a JSON or array lookup; a polymorphic association by its record's
name), the model searches the column itself with a class method:

```ruby
class Device < ApplicationRecord
  def self.vs_config = { columns: { mine: { search_ui: :select, options: { select: { 'yes' => :yes } } } },
                         search: { optional_columns: [ :mine ] } }

  # condition: the advanced search's { 'operator', 'value1', 'value2' };
  # user: the person searching. Returns the query, narrowed.
  def self.vs_search_mine(query, condition, user:)
    condition['value1'] == 'yes' ? query.where(owner_id: user.id) : query
  end
end
```

The method takes the place of the column's `search_sql` (none is needed):
a list column with one is a search column by default, and a search-only
column (listed in `search.columns` or `optional_columns` alone) is a column
of its own, labeled like any other. As with `search_sql`, a column the
person may not read is never searched, and the query goes into the list's
subquery of ids, so a join never repeats a row. The text box doesn't use
it. A dashboard widget can open its list searched by such a column (see
[Dashboard](actions.md#dashboard)).

A polymorphic `belongs_to` has no one table to join: its `search_sql` must
stand alone, a subquery
(`(SELECT projects.name FROM projects WHERE links.target_type = 'Project' AND projects.id = links.target_id)`),
or search it in Ruby.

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
- What users type is kept as typed and shown as text: the client renders
  plain values (labels, association cells, dialog and help titles) as text,
  and the HTML the gem builds (messages, list cells) escapes them. Columns
  that hold HTML are sanitized on the server before they're saved, whatever
  writes them (a form, a hook, the console): `form_ui: :editor` columns and
  columns declared `html: true` (the gem's translations) keep the editor's
  markup (headings, lists, tables, links, images, YouTube videos, colors and
  alignment) without scripts, event handlers, `javascript:` links, forms or
  inputs, `<style>`, positioning styles or the app's layout classes
  (`modal`, `is-overlay`, ...). A menu link must be a model, a path of the
  site or an `http(s)://` address (never `//host` or `/\host`, no spaces or
  backslashes); another site's page always opens in a tab of its own, even
  when the entry says to open inside, since only the site's own answers are
  trusted. When your hooks build HTML around a
  value, escape it (`ERB::Util.h`).
- Every HTML the client shows (`html`, a link's HTML, messages, help pages,
  dashboard widgets, translations) is sanitized in the browser first
  (DOMPurify): markup and inline styles stay, scripts, event handlers,
  `javascript:` links, `<style>`, forms and inputs, named link targets and
  positioning styles are removed, and embedded videos are kept from YouTube
  only. A value that came from users can't run script in someone else's
  browser, but escape it anyway when you build HTML around it
  (`ERB::Util.h`), so it shows as typed.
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
the user may read (`Project.authorized_query(user)`), a to z by label, each
labelled by `to_label`. It's required unless the association is
`optional: true`. The value saved is the foreign key (`project_id`), so put
the association name (`:project`), not the column (`:project_id`), in
`create.columns`.

**Many records: searched on the server.** A select sends at most
`config.select_limit` records (default 100). With more, it sends the first
of them (by `vs_select_order`), the current value always among them, and
a **Show 100 more** row (how many are left) that adds the next page below;
its search box asks the server for the records matching what's typed (Show
more then pages through those): the form's own refresh, for that field
alone (`_only_`, with the field's `search` and `offset`), so the same rules
and scope apply. Fewer: all of them, filtered
in the browser as before. Three class methods shape the search, each with a
default:

| Method | Default |
| --- | --- |
| `vs_select_search(query, text)` | each word of `text` in one of `vs_select_search_columns` (`ILIKE`), or the whole id |
| `vs_select_search_columns` | the text columns, none secret (password, digest, token, secret, key, encrypted) nor a file |
| `vs_select_order` | by `name` (or `title`, `label`, `display_name`, `login`, `email`, `mail`, `address`, `subject`), else by id |

Override `vs_select_search` when the label is made of more than its own
columns (an address, its name and its domain's):

```ruby
def self.vs_select_search(query, text)
  query.joins(:domain).where("mailboxes.name || '@' || domains.name ILIKE ?", "%#{sanitize_sql_like(text.strip)}%")
end
```

A select's records never load their files or any binary column (a label
needs none: a model whose `to_label` does gets all of it), and their
`belongs_to` links are preloaded, polymorphic ones too: one query each, not
one a record.

**In lists**, the cell shows the parent's `to_label`. It's a link when the
user may read that parent; clicking it opens the parent's Properties without
leaving the list: in a pop-out window, or under the row with the
`panel_popout` setting off (see [The Vue client](client.md#the-vue-client)).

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
  other users' browsers (see [Live updates](client.md#live-updates)).

**Sorting** by a `has_many` column sorts by the count, with no configuration.

**What the count counts** can be narrowed with `count_conditions:`: only the
children matching it are counted, in the list, its sorting, Properties and
the recycle bin, while the nested list still shows them all. The gem's Users
and Groups count enabled memberships (and Groups enabled grants) this way;
a user's Permissions count is the enabled grants they hold (enabled grants
of enabled groups, through enabled memberships):

```ruby
columns: { tasks: { count_conditions: { done: false } } } # open tasks counted
```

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
[Authorization](authorization.md#authorization)). A group with `read` on project Apollo and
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
exists (return `[[id, label], ...]`), otherwise the records the user may read,
limited and searched as any select of records (see
[`belongs_to`](#belongs_to-a-select-in-forms-a-link-in-lists)).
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
