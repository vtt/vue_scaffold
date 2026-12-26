# Audit trail, comments, export and import

The audit trail and recycle bin, IP locations, comments on records, and export/import. Back to the [README](../README.md).

## Audit trail and recycle bin

`scaffold :auditing` (or `include VueScaffold::Auditable`) records every
create, update and delete in `admin.audits`. Each entry holds the attributes
and changes, the operator, the IP address and its location (through
`config.ip2location`, see [IP locations](#ip-locations-ip2location)), and the time.
An entry with no operator is shown as **Anonymous** when it has an IP address
(a visitor's change, by the
[Anonymous group's](authorization.md#visitors-the-anonymous-group) grants)
and as **System** when it has none (a job, a task).

With replication and more than one active node, the Audits list also shows
**Node**, between Location and Operator: the node each entry was written on
(a sign-in: the node the person reached). It comes from the entry's version
(its origin, [replication.md §6.4](design/replication.md#64-versions-on-the-row-__vs_sync__)),
nothing stored for it, so entries from before a second node joined show it
too; searched and sorted by name. A single node doesn't show it: every entry
would be its own.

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
  half-way;
- the permissions `recycle` (see the bin), `recover` and `expunge`.

A record deleted before a migration changed its table still lists, shows
and recovers: its saved row is taken as far as the table still has columns
for it. A column dropped since is left out (its value stays in the audit
trail), and a column added since takes its default, as for a new record.

The trail is written once and never rewritten. A deletion is a `deleted`
entry, with the entries of the children deleted with it under it (the
Audits screen lists the top one; its **More** opens the rest). Recovering or
expunging it adds a `recovered` or `expunged` entry of its own, by whoever
did it, from where and when, with the same tree of the records that came
back (or went): a user recovered without its memberships (they stay in
their own bin) has none under it, and the memberships' entries, still
under the user's deletion as written, are marked `detached` in their meta
so their bin lists them. Each of these entries points to the
deletion it closed: its details show the record as it was deleted, and when
and by whom. The deletion is only marked out of the recycle bin. With the
deletion gone (removed with its month by the audit retention, below), a
recovered record's entry shows the record as it is now, and an expunged
one's the record's label, kept for that. Expunging erases nothing: the
deleted record's last values stay in the trail until the retention removes
them. Audit entries have one time, `created_at`.

An entry's own fields (its record, event, data, message, parent, operator,
place and time) never change once written. What the gem adds later goes in
its `meta`, beside them: a deletion's `recycled` and `detached` marks. A
message's values go in `meta` when the entry is written and are shown as
they were then (single sign-on's entries name the provider: its label at
that moment, below). A record whose row changes class (one table with a
class per kind, an account becoming a shared mailbox) keeps its entries
under the class it had when each was written: the model names every class
its rows may have had (`vs_audit_item_types`), and its **Audits**, their
count, and who may read them take them all.

Deleting a record does what its associations declare, at every level, as
Rails would:

| `has_many` / `has_one` | its children when the record is deleted |
|---|---|
| `dependent: :destroy`, `:delete_all` | deleted with it, kept with it in the recycle bin (audited models) |
| `dependent: :nullify` | stay, without the link (recovering the record doesn't link them again) |
| `dependent: :restrict_with_error`, `:restrict_with_exception` | the delete is refused while there are any |
| nothing, foreign key `ON DELETE CASCADE` | deleted with it, kept with it in the recycle bin: the database would delete them anyway, so they're never lost unrecorded |
| nothing, any other foreign key (or none) | the database decides: `SET NULL` clears the link, `RESTRICT` refuses ("in use by"), none leaves them |

A child with two parents goes with whichever parent declares (or cascades)
it, even when the other still points at it: declare `dependent:` on the
side that owns it. The gem's own models declare `dependent: :destroy` where
their records go together (a group's subgroups, memberships and grants, a
record's notes and the grants on it).

Users see the audits of the records they may read, including the history of
deleted records they could read. IP addresses and locations are always shown
to signed-in users: the trail is for transparency. Visitors see what changed,
never who changed it nor from where (see [Visitors](authorization.md#visitors-the-anonymous-group)).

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

### Bookkeeping columns: not tracked

A column a job rewrites on every run (a sync's `synced_at`) would fill the
trail with entries that say nothing and keep moving the record's
`updated_at`. Name such columns:

```ruby
def self.vs_untracked_columns = %w[synced_at]
```

A save that changes only these writes them, makes no audit entry, and
leaves `updated_at` as it was: a sync that found nothing new leaves no
trace. A save that changes anything else is recorded and timed as usual,
and its entry leaves the untracked columns out.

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
secrets, so that a restored database keeps its passwords; exports are
always encrypted (see Export and import).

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
VueScaffold::Audit.generate(event: :security, item_type: 'Project', item_id: project.id, message: 'moved', meta: { 'month' => '2026-12' })
VueScaffold::Audit.set(message: 'imported', message_meta: { 'entries' => 12 })  # the next entry's message, and its values
```

A message is a translation key under `audit.messages` (shown in the
reader's language); its `%{...}` values come from the entry's `meta`, as
written (`month`, `entries`, `months`, `provider`, `device`, `secrets`,
`rows`, `file`, `search`): write them as they
should read, never something looked up again when the entry is shown.

**Partitioned by month.** `admin.audits` is range-partitioned on `id`, so it
can grow to many millions of rows, and old months can be removed at once
(`DETACH PARTITION`, then `DROP TABLE`) instead of by a mass `DELETE`.
Removing a month also removes those deletions from the recycle bin.

- Audit ids are UUIDv7, which begin with their creation time, so each month is
  a range of ids. Ruby makes them (`SecureRandom.uuid_v7`), and the column's
  default makes them too for rows inserted another way: PostgreSQL's
  `uuidv7()`. An id from
  elsewhere (say a UUIDv4) lands in the `audits_default` partition.
- Partitions exist for the current month and the three after it. They are
  kept ahead once a day per process, on the first request; for a cron job,
  run `bin/rails vue_scaffold:audits:partitions`, which also lists them.
- **Retention.** The `audits_retention_months` setting (Configurations
  screen, site admins) removes old months: `0` = unlimited, the default,
  keeps the whole trail; `12` removes a month once its last day is 12 months past, so every
  entry is kept at least 12 months. The same daily check removes them
  (`DETACH PARTITION`, then `DROP TABLE`). Each removal is recorded in the
  setting's own history (its Audits), as a `retention` entry by System:
  "Audit trail of 2025-05 removed (entries: 12,345; retention: 12 months)",
  written in the current month, so a removal never takes its own record.
  It is logged too. The app sets a
  floor in code, `config.audits_minimum_retention_months` (6 by default):
  the setting can't be saved lower, and reads as at least the floor if it is
  raised later. A removed month is gone for good, except from your
  database backups.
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
whose groups hold the `comment` permission somewhere in it (the
[Anonymous group](authorization.md#visitors-the-anonymous-group) included,
for visitors and everyone), or whoever the model's own rules allow. Others don't see the
column (in lists or Properties). The gem's own users, groups, memberships
and permissions take no permission records: there, whoever may update a
record may comment on it (`VueScaffold.comment_permission(model)` says which
permission a model asks).
Clicking the count opens the record's comments, like any nested list (in a
pop-out window, or under the row):

- **New** adds a comment; the author is whoever is signed in (a visitor's
  comment has none).
- Each comment has its own **Notes** count, which opens its replies the
  same way, at any depth. A reply follows the rules of the record at the
  top of its thread.
- Deleting a comment deletes its replies, and both can be recovered from the
  recycle bin.
- Deleting a user keeps the comments they wrote, and everyone's replies under
  them: the author shows as their name struck through ("Deleted user" when
  pointed at), kept on each comment as they went (`data['author']`;
  `user_id` set to NULL). A visitor's note shows "Anonymous".

Who may do what with a comment (site admins anything):

| | A model with permissions | The gem's users, groups, memberships, permissions |
| --- | --- | --- |
| Read | read the record, and hold `comment` on it | read the record |
| Add | `comment` on the record | `update` on the record |
| Edit | its author, holding `comment`; a comment with no author (a visitor's): who holds `comment` and `update` on the record | its author |
| Delete | holding `comment`: its author, or who may delete the record | its author, who may delete the record, or the user it is about |
| Recycle bin (recover, expunge) | as delete | as delete |

So without `comment` on a record, its comments don't exist for that person,
their own included; nobody rewrites what someone else wrote; and a user
reads, adds and removes comments about themselves (they may update their own
user record), but never rewrites another's.

Visitors follow the Anonymous group's grants, like anyone. They are nobody's
author: a comment with an author is never theirs to edit, and theirs have no
author, so whoever may update the record (`comment` and `update`), visitors
included when Anonymous holds both, may edit them instead of deleting and
adding them again. The gem's own users, groups, memberships and permissions
refuse visitors.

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
restore later or move to another database. (A list as a spreadsheet, for
people to read, is **Download CSV** instead: `list: { csv: true }`, see
[Downloading a list as CSV](screens.md#downloading-a-list-as-csv-list--csv-true-);
rows added or changed from a spreadsheet, each as a form save, is **Upload
CSV**: [Uploading a spreadsheet](screens.md#uploading-a-spreadsheet-into-a-list-list--csv_upload-).)

| Menu entry | Does |
| --- | --- |
| **Export** (a row, or the marked rows) | downloads those records as a `.json` file |
| **Export all** | downloads every record of the list (under the parent row, in a nested list) |
| **Import (keep existing records)** | restores a file: adds the records that are missing, leaves the others as they are |
| **Import (overwrite existing records)** | the same, and puts the exported values back into records that exist |

**What a file holds.** Each record with all its columns, ids and timestamps
included, and everything below it: every `has_many` and `has_one`, all the
way down, including comments and their replies. Left out, whatever the
association is called or keyed by: the audit trail, sessions, the
permission grants on records (they belong to the destination database; a
group's own grants go with it), and the platform's records below your
records (see below), plus `lock_version` and anything you list:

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
between databases even when ids differ. Only foreign keys hold references,
of the association's model, looked up by a unique key of that model: a JSON
value shaped like one is restored as it is.

**Restoring is all or nothing.** It runs in one transaction. Records are
matched by id, then by their unique columns. Children always land under the
record they're nested in. Validations, callbacks and the cleaning of text
(see `form_ui: :editor`) are skipped (a restore
puts back data that was valid where it came from, without side effects like
default records being created twice), but database constraints still apply.
The first problem stops the import, nothing is saved, and the message says
what went wrong: a reference that's not in this database, a record the user
may not import, or a constraint. Imported records get audit entries as usual.

**A schema changed since the export.** Before anything is restored, the
import compares the columns of every model in the file's tree (root,
branches and leaves) with this database's. When they differ, it asks first
and says, per model, what importing does:

- a column added since the export: existing records keep their value, new
  ones get the default (a required column with no default makes the
  records the import recreates fail);
- a column (or association) in the file but no longer in the database: its
  values are dropped.

Continuing imports what both have in common; cancelling imports nothing. A
file whose columns match imports straight away. While the question is open
the server keeps the uploaded file (still encrypted) in the gem's file cache
directory (`attachment_cache_path`, under `imports/`), for that user and
model only, so continuing doesn't upload it again; it's deleted after the
import, on cancel, or after an hour. With several servers (or job workers
elsewhere), share that directory (as for attachments); otherwise a
confirmation that reaches another server makes the browser send the file
again. Code calling
`serialization_import` itself can ask first with
`Model.serialization_schema_changes(data, user:)`.

**Who may export and import what.**

- Grants are checked on the records being exported or imported (the
  screen's model), not on what's below them. The file is encrypted and
  signed, so it can't be read, forged or changed without the key: what an
  import puts back is exactly the tree that was exported.
- Export includes the records the user holds `serialize` on, each with its
  whole tree (tasks, files, ...), without checking grants on each child. A
  grant with descendants on a parent covers what's below it.
- Import needs `deserialize` where each of the file's records lands: on the
  record when it exists, otherwise on the place it's created (a model-wide
  grant, or the parent it lands under). Its tree comes back with it, each
  child under the record it's nested in. `read`, `serialize` and
  `deserialize` on Project are enough to back up and restore projects with
  everything below them, without the right to create or change any of it.
- **The platform's records never travel below your records**, for anyone,
  site admins included: an association from one of your models to users,
  groups, memberships or permissions (even one on existing columns, like
  `has_one :account, class_name: 'VueScaffold::User', primary_key: :email,
  foreign_key: :email`) is left out of exports, and an import refuses a file
  that holds such records ("can't be imported with this record"). Otherwise
  an old file could put back a user's admin flag or password. Their own trees
  (a group with its grants, a user with their memberships) are exported and
  imported from their own screens, by site admins only.
- Models without rules of their own (`scaffold :private`) go along with
  a record like any child, for everyone: their security is the app's to
  provide (see [authorization](authorization.md)). A record's comments (notes) go with it for everyone. The
  gem's other models (languages,
  translations, menus, ...) follow `serialize` and `deserialize` like your
  own.
- An import checks grants once, on the file's records, then restores their
  trees without per-record checks.
- A nested list exports only its own model's records, under a parent row
  the user can read.
- Admins may do everything.

**Encryption.** Every export encrypts its records (AES-256-GCM, with a key
derived from the `serialization_encryption_key` setting and a salt per
file); the header (model, version, when and by whom) stays readable. When
the setting is empty the gem fills it with a random key
(`SecureRandom.hex(32)`) at startup, without an audit entry. A key must be
at least 32 characters: a shorter one (or an empty one) can't be saved, and
if the setting holds one anyway, every export and import is refused until
it's fixed. Imports take encrypted files only, with the same key: a file
can't be read for its secrets, nor changed, reordered, cut short or written
by hand (say, to put a note under someone else's name). The setting, like
all the gem's settings, shows to site admins only (see Settings in the
reference). To move data between sites (production to staging, say), a
site admin gives both the same key on their Configurations screens.

**Any size.** An export streams to the download while it reads the
database, and an import reads the uploaded file from disk a part at a time,
so memory stays the same for a hundred records or a hundred million. The
records are compressed (deflate) before they're encrypted: a file is several
times smaller than its records' JSON.

**Imports run in the background.** Once the file is uploaded (and the
schema question answered), the request authorizes queuing the import, and
the import runs as a job (`VueScaffold::ImportJob`); the page shows its
progress in the status bar's corner, and its result when it's done, in every browser
where the person is signed in. Its state is kept next to the upload, so a
browser that reconnects (or opens later) shows it too, until its result is
seen: closing the result in one browser drops it from the others (unseen
results go after a day). The job authorizes
the import again at the start of every run, the first and any rerun after a
failure (a restart, a database error): the person signed in is still
enabled (and may still simulate whom they simulate), still holds
`deserialize` there, and still reads the parent row of a nested import; the
file's records are then judged by the rights the run started with. A
failed run keeps the file for a rerun; it goes once the import is done. It runs on `config.import_queue_adapter`:
`:async` by default, a thread in the web process with nothing to set up (a
restart stops it, and the whole import rolls back). An app with its own job
workers sets `nil` to use its adapter (Solid Queue, Sidekiq, ...); its
workers must then reach the gem's file cache directory, where uploads wait.

**Behind a proxy, allow big uploads.** An export file can be large, and a
proxy's own limit on a request's body refuses it before Rails sees it
(nginx's `client_max_body_size` is 1 MB by default): the page then says
the file is too large (`413`). Raise it for the app, e.g.
`client_max_body_size 512m;` in nginx's server block.

**Exports from a screen run in the background too.** Export (a row, the
marked rows, or the whole list) asks with `_background_`: the request
queues the export (`VueScaffold::ExportJob`) and answers at once with its
id; the page shows its progress in the status bar's corner, and when the file is ready
the browser that asked downloads it (`serialize_download`, its id; for that
person or visitor session only, within an hour). The person's other
browsers (or this one, reloaded) offer its link instead, until it's
downloaded or the notice is closed. The job checks the export again when it
runs (the person still enabled, still holding `serialize`, the parent row of
a nested export still readable); each record, as any export, by its own
`serialize`. Nothing holds a web request meanwhile, and no proxy can cut a
long one off halfway. It runs on `config.export_queue_adapter` (as imports:
`:async` by default; `nil`, the app's job workers, which must reach the
gem's file cache directory, where the file is written). Without
`_background_` (a script, a link opened directly) the export streams as it
is written, as before.

**The format** (version 1, `.vsdump`) is lines: a readable header, then
chunks, each deflated, encrypted and signed with the file's id and its
number. The header names the screen it came from (`model`), a random id
for the export (`file`, signed into every chunk), the `salt` that gives the
file its own key, and a key `check` (the file id signed with that key): an
import with another key stops there and says so, and once it matches, any
chunk that doesn't open means the file was changed or damaged ("part N
doesn't match"); a missing end, that it's incomplete. Chunks hold up to
1,000 records or about 8 MB (a bigger record, a chunk of its own), already
compressed: the file isn't gzipped. One limit holds for both sides, the
`serialization_chunk_limit` setting (MB; 128 by default, changed at any time
on the Configurations screen): an export with a
record bigger than that on its own stops, naming it (the download is cut
short and the reason shows on the page), so no file is made that an import
couldn't read; an import refuses a longer line. While it opens a chunk an
import holds 4-5 times that in memory. The header and the schema chunk
(what the upload request reads) are read up to 5 MB each.

```
{"format":"vue_scaffold","version":1,"model":"Project","file":"9f2c…","salt":"…","check":"…","exported_at":"…","exported_by":"admin","compression":"deflate"}
<chunk 0: the schema: every model of the tree with its columns and associations>
<chunk 1: up to 1,000 records>
…
<last chunk: the end, with the number of chunks and records>
```

Opened, the records are flat, each parent before its children:

```json
{ "records": [
  { "_model": "Project", "id": "0195…", "name": "Apollo", "due_on": "2026-12-31",
    "owner_id": { "_ref_": "User", "id": "0193…", "key": { "email": "alice@example.com" } } },
  { "_model": "Task", "_parent": { "model": "Project", "id": "0195…", "association": "tasks" },
    "id": "…", "name": "Launch", "project_id": { "_ref_": "Project", "id": "0195…" } }
] }
```

In code: `Project.serialization_export(user:, scope: Project.where(...))`
returns the file as text (`VueScaffold::Serialization::Exporter#each_line`
streams it), and `Project.serialization_import(file, user:, overwrite: false)`
(the file's text, its path or an IO) restores it right away and returns a
result with `ok?`, `counts` and `errors`. The menu entries are built-in
actions named `serialize`, `serialize_all`, `deserialize` and
`deserialize_overwrite`; turn one off with `actions: { deserialize_overwrite: false }`.
