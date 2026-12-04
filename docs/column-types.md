# Column types

The input, output and search of each column type, the limits the schema gives, and what the database's own rules turn into. Back to the [README](../README.md).

## Column types at a glance

The input, list output and search each PostgreSQL column type gets with no
configuration. Columns of the types marked *custom* are left out of default
lists and forms; list one in the config to show it.

| Column type | Form input | In lists | Search |
| --- | --- | --- | --- |
| `string` / `varchar(n)`, `citext` | one-line text (`maxlength` *n*) | text | contains, begins with, ... (and the text box) |
| `text` | multi-line text | text | contains, ... (and the text box) |
| `integer`, `smallint`, `bigint`, `oid` | number, within the type's range | number | =, >, between, ... |
| `decimal(p,s)`, `numeric`, `real`, `money` | number, within its digits (`money`: 2 places) | number, its decimal places | =, >, between, ... |
| `boolean` | checkbox | tick | true / false |
| `date` | date picker | local date | between, =, ... |
| `time` | time picker | local time | between, =, ... |
| `timestamp`, `timestamptz` | date-time picker (local time) | local date-time | between, = (its minute), ... |
| `interval` | hours, minutes, seconds | `1:30:00` | in seconds (`1:00:00`) |
| Rails `enum` | select of its keys | its label | equals |
| PostgreSQL enum | select of its values | its label | equals |
| `uuid`, `inet`, `cidr`, `macaddr` | text, its format checked | text | contains, ... |
| `bit(n)`, `bit varying(n)` | text, 0s and 1s of its length | text | contains, ... |
| `xml` | multi-line text | text | contains, ... |
| arrays (`type[]`) | a list editor, items of the type's input | tags | has item (its type), contains |
| ranges (`int4range`, `int8range`, `numrange`, `daterange`, `tsrange`, `tstzrange`) | from and to, either open | `1 – 10`, `from 5` | contains a value, overlaps a span |
| `bytea` | a file ([Files](files.md)) | name and size, a download link | has a file / no file; name, type, size |
| `text` with `form_ui: :file` | a file in base64 | name and size | has a file / no file; name, type, size |
| `json`, `jsonb` (*custom*) | listed: JSON text, checked | compact JSON | contains |
| `hstore`, `tsvector`, geometric types (*custom*) | a [column hook](screens.md#column-hooks-computed-values-and-custom-inputs) of your own | | |
| generated columns (`GENERATED ALWAYS AS`) | none (read-only) | its value | as its type |

String options add their own checks: `email: true`, `url: true`,
`tel: true`, `color: true` ([Formats](#column-types)); `minlength`,
`maxlength`, `minimum`, `maximum` narrow the schema's limits.

## Column types

**Inputs (`form_ui`).** The default comes from the column type:

| `form_ui` | Use |
| --- | --- |
| `:string` | one-line text (default for strings and `citext`) |
| `:text` | multi-line text (default for `text` and `xml`) |
| `:editor` | rich text (Tiptap): headings, lists, links, tables, images, code, YouTube. The only input that keeps HTML: the server removes markup from every other string or text column, and what runs (scripts, event handlers, `javascript:` links) from this one |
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
hook](screens.md#column-hooks-computed-values-and-custom-inputs) gives an input of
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
