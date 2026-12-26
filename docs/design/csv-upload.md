# Upload CSV: design

Status: **built (2026-12-26)**: `Handler::CsvUpload`, `VueScaffold::CsvReader`,
`VueScaffold::CsvUploadJob`, the preview in `VsContextMenu`; how to use it
in [screens.md](../screens.md#uploading-a-spreadsheet-into-a-list-list--csv_upload-).
Uploads need someone signed in (never a visitor). Counterpart of Download CSV
(`list: { csv: ... }`, `Handler::CsvDownload`): a spreadsheet uploaded into
a list, adding rows and changing existing ones, with a preview before
anything is written. Authorization is the point of this document: an upload
is a batch of form saves, and must never allow more than the same person
could do one row at a time in the form.

Back to [replication.md](replication.md) (§10 on unique values matters here).

## 1. What it is, and isn't

- **Is:** a CSV file, uploaded from a list's menu, that creates new rows and
  updates existing ones in that list (under the parent row, in a nested
  list). Its format is Download CSV's: a header row of column labels, so a
  downloaded file, edited in a spreadsheet and uploaded, works.
- **Isn't:**
  - a backup restore (that's Export/Import, encrypted, whole trees,
    `serialize`/`deserialize`);
  - a delete: rows missing from the file are left alone, never deleted;
  - a way around the form: no column, value, row or parent the form wouldn't
    take from this person.

Name: **Upload CSV** (the menu entry beside Download CSV; "Import" is the
backup's). Config:

```ruby
list: { csv: [ :address, :name, :enabled ],             # Download CSV (built)
        csv_upload: { columns: [ :address, :name, :enabled ], key: :address } }
```

- `columns`: the columns a file may set (an allow-list, as `csv:` is for
  downloads). Off unless the model lists them.
- `key`: the column (or columns) that finds an existing row, a unique one.
  Without a key, an upload only creates.

## 2. The flow

1. **Upload** (HTTP, like Export's files): the file is kept as the
   uploader's own pending file (`VueScaffold::Serialization::Pending`, the
   import's store: owned by the user, gone after a day).
2. **Preview** (nothing written): every row is checked as it would be saved
   (§4), inside a transaction that's rolled back. The person sees:
   - per row: new, changed (which columns, old → new), unchanged, or the
     error;
   - the columns that will be set, those left as they are (§4.3) and any
     header refused (§4.3).
3. **Apply** (after "Upload N rows"): the same file (its hash checked, so
   it's the file previewed) is checked again from scratch, never trusting the
   preview, and saved in **one transaction: all or nothing**. Any row
   that fails then (someone changed something since the preview) rolls back
   everything, and the person gets a fresh preview.
4. **Large files** (over a few hundred rows) apply in a background job (the
   import's `ImportJob` infrastructure: progress at the bottom of the page,
   a notice when done), under the same person and the same checks.

## 3. Who may upload at all

- The model opts in (`csv_upload:`). Platform models (users, groups,
  memberships, permissions, sessions, audits, comments: `NON_PERMISSIBLES`)
  can't: they have rules of their own that a spreadsheet would bypass.
- The menu entry shows to whoever could use the form for it: `create`
  (model-wide, or under the nesting's parent), or `update` on rows of the
  list. **No new permission**: each row's create or update, the form's
  rights, is enough (a separate `upload` permission was considered and
  declined: every row is the same change the form allows).
- Then each row is authorized on its own (§4). Having the menu entry proves
  nothing about any row.

## 4. Each row, exactly as the form

An upload row goes through the code the form uses (`action_create`,
`action_update`), not a copy of it, so the two can't drift apart.

### 4.1 New or existing

- With a `key`: the row whose key value matches, **among the rows this
  person's list has** (`list_query`: the model's rule, `authorized_query`,
  and the nesting's parent). A match there is an update; none is a create.
- A key value that exists **outside** what the person may read is not
  shown as existing. Their row is a create, and saving it fails on the
  unique value as the form's create does ("has already been taken"). That
  says no more than the form already says.
- A key value that appears twice in the file is an error on both rows.

### 4.2 Authorization, per row

- **Create:** the model's `create` (as the form's New), then the record
  built from the file's values, then `record.authorized_for?(user,
  'create')` on the record as it would be saved. That's where the
  placement rule (a new row must be allowed under its parent) is checked,
  as in the form.
- **Update:** the matched row's `update` before the change (as stored), then
  again after the values are assigned (as it would be saved: moving a row
  under a parent they can't write is refused), as the form and the batch
  update do. A row they can't read is never matched (§4.1). One they read
  but can't change is "not allowed".
- **Optimistic locking:** the row's `lock_version` at preview time is kept.
  A row changed by someone else between preview and apply fails the apply
  (§2.3).
- Everything runs under the action's write guard
  (`WriteGuard.with_action_permission`), as every scaffold action does. A
  write the person may not make anywhere in the save (a callback writing
  another table) rolls the upload back.

### 4.3 Columns

A file's header is matched by label (in the person's language, as Download
CSV writes them) or by column name. Each column is then one of:

- **set:** in `csv_upload: columns`, in the form's columns for that action
  (`create` for new rows, `update` for existing ones: `action_columns`, with
  `vs_form_columns`), and allowed to this person
  (`authorized_column_for?`). That's what `form_fields` already decides.
- **left as it is:** a column the list shows but this person can't set (a
  count, an "updated by", a column readable but not writable to them). A
  downloaded file has those. Shown in the preview, never written.
- **refused:** a header that's no column of the list, or a column this person
  can't read. The file is refused before any row, so nobody believes a
  column was changed that wasn't, and a refused name reveals nothing beyond
  "not a column you have".

Never set, whatever the config: the id, timestamps, `lock_version`, the
audit column, generated columns, secrets (`secrets:`), file columns, JSON
columns, has-many associations, and the nesting parent's column (§4.5).
In the first version also left as they are: ranges, durations, polymorphic
links and an app's own inputs (a text a cell can't be read back from with
certainty).

### 4.4 Values

- Parsed as the form's: `permitted_params` and `format_errors` (numbers,
  dates and times in the person's time zone, durations, ranges, arrays,
  sizes), then the model's validations and callbacks. The backup's import
  skips validations, but this doesn't: a file from anywhere isn't trusted.
- **Choices** (selects, enums) by their label as shown, or their value.
- **Booleans:** true/false, yes/no, 1/0, and the person's language's yes/no.
- **Associations** (`belongs_to`) by their label, resolved **only among the
  records the form's select would offer this person**: the target model's
  `authorized_query(user)` and its `vs_select_scope`. So a file can't point
  at a record they can't see, even by guessing its name. A label matching
  more than one record is an error naming the row, never "picked the first".
- Text sanitized as the form's (`SafeHtml` where the column is HTML).
- The `'` Download CSV puts before a formula-looking cell is taken off again
  (only there: a value that begins with `'` and then `=`, `+`, `-`, `@`).
- An empty cell: the column is emptied (NULL, or the default where the form
  would), as clearing the field in the form does. A column the file
  shouldn't touch is left out of the file (its header), not left blank.

### 4.5 Nested lists

Uploaded from a nested list (a list's rows under a parent row): every row
goes under that parent. The parent's column isn't taken from the file
(and where it's part of the key, the key takes the parent row). The
parent must be readable (as the nested list itself checks), and each new row
passes the placement rule under it (§4.2).

## 5. The file

- UTF-8 (with or without a byte order mark). A file that isn't UTF-8 is
  read as Windows-1252 (what Excel saves as "CSV" on Windows), and the
  preview says so.
- Comma, semicolon or tab delimited, taken from the header line (Excel uses
  semicolons in locales whose decimal mark is a comma: German, French...).
- RFC 4180 quoting; CRLF or LF.
- **Limits:** `config.csv_upload_limit` rows (default 10,000) and a size cap
  (default 10 MB). A file over either is refused before any row is read.
  Uploads count against the user's pending files like imports.

## 6. Audit and replication

- Each row saved has its ordinary audit entry (created or changed, by whom,
  from where), all nested under one entry for the upload: "Uploaded
  `<file>`: N created, M changed" (`csv_uploaded`). So the trail shows the
  upload as one thing with its rows under it.
- A refused upload (authorization, a refused header) is a security audit
  entry, like a refused write.
- One transaction is replicated as one: hence the row limit. A key the
  upload claims (a unique value, replication §10) is claimed like any
  form's.

## 7. Not in the first version

- Undo of an upload (deleting what it created, putting back what it
  changed): the audit trail has what's needed; later.
- Deleting rows absent from the file.
- has-many children in the same file (a list and its subscriptions).
- Uploading into the platform's models (§3).

## 8. Tests (when built)

- Off by default: no menu entry, `upload_csv` 404.
- Authorization, each refused with nothing written:
  - a member uploads into rows of a project they don't read: those rows
    are creates that fail on the unique key, never updates;
  - a row moved under a parent they can't write;
  - a column readable but not writable to them;
  - a column outside `csv_upload: columns`;
  - an association label naming a record outside their select;
  - a non-permissible model;
  - a write guard refusal in a callback rolling the whole upload back.
- Round trip: Download CSV, edit a cell, upload. One row changed, nothing
  else, and the downloaded counts and "updated by" left as they are.
- Preview writes nothing (row counts and audits unchanged).
- Apply re-checks: a row changed between preview and apply rolls everything
  back.
- All or nothing: one invalid row, nothing saved.
- Nested: rows go under the parent; the file's parent column is ignored.
- Values: labels of choices, booleans in the person's language, dates in
  their time zone, the formula `'` taken off, ambiguous association labels
  refused.
- File: a semicolon-delimited Windows-1252 file; over the limit refused.
- Audit: one upload entry with each row's entry under it.

## 9. Decisions (2026-12-26, all as proposed)

- **Naming:** "Upload CSV", `list: { csv_upload: { columns:, key: } }`.
- **Permission:** each row's create/update, as the form; no `upload` permission.
- **Errors:** all or nothing; any row failing at apply rolls back the whole
  file and shows a fresh preview.
- **A key value outside what the person may read:** a create, failing on the
  unique value as the form's does.
- **An empty cell:** empties the column, as the form.
- **First list:** Subscriptions (key: list + address), in postgrid.

## 10. The form's links (checked 2026-12-26)

Whether a crafted form request could set a `belongs_to` to a record the
person can't read: no. Since ca32e82 the handler's `foreign_keys_refused?`
asks, for every link a create, update or batch update sets or changes, that
it names a record the link's select would offer them (readable, the model's
`vs_select_scope`, a polymorphic link's declared type), or a parent they may
create under; otherwise "is not included in the list" (406), the same for a
missing record and a hidden one. WebSocket commands run through the same
handler. Not asked, by design: links left as they are, the nested list's
parent (checked as the list opens), parents under a model-wide create; site
admins. Collection writers (`group_ids=`, `memberships=`) are never taken
from a request (`form_fields`). Tests: test/integration/foreign_key_choices_test.rb.
The upload resolves labels only among readable records (§4.4) and never
takes ids, so it needs nothing more; its tests (§8) include a link label
naming a record the person can't read.
