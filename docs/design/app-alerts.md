# App alerts: design

Status: **built (2026-12-26)**: `VueScaffold::Alerts` (settings, the round,
emails), `VueScaffold::Alert` (Maintenance > Alerts), `AlertsJob`,
`d.alerts`, `/_vs/alerts/health`; how to use it in [alerts.md](../alerts.md).
Replication's side moved (§9.1); postgrid moved over (§9.2).

**The rule (the user's, 2026-12-26): two separate components.**

- **Replication alerts** belong to replication and are **mandatory**: with
  replication on, every alert is always recorded in its table (Replication >
  Alerts), whatever the settings. Their email settings come from
  `config/replication.yml` alone. `alerts.to` may be left out for now: then
  nothing is emailed, and boot warns (§9.1). Replication never reads the app's
  alert settings.
- **App alerts** (this document) are the host app's general alerts:
  **optional**, off until the app configures them, configured in the app
  (`config.alerts`), never from replication.yml. They work the same with or
  without replication.

Back to [replication.md](replication.md) (§15 is replication's alerts;
§14.4 the same-id rows every node writes, which this reuses).

## 1. What it is, and isn't

- **Is:** a way for the host app to say "something is wrong" and have the gem
  keep it, show it, email it after a delay, repeat the email while it lasts,
  email again when it clears, and keep its history. Raised two ways: a
  **check** that the gem runs every so often and that returns what's wrong now
  (gone from the answer: cleared), or an **event** the app raises from
  anywhere (`VueScaffold::Alert.raise!`) and clears when it's over (or that
  expires by itself).
- **Optional.** An app that declares no check, kind or recipients has none of
  it: no menu entry, no job, no round, no widget (§5.3).
- **Works without replication.** A single app with no replication.yml has it
  too: one node, no peers.
- **Isn't:**
  - replication's alerts. Those keep their checks, their table
    (`admin.vs_alerts`, each node's own), their page (Replication > Alerts),
    their email settings and their recipients, all from replication.yml's
    `alerts:`. Nothing of the app's goes into them, and nothing of theirs into
    the app's (§6.3).
  - a monitoring system. No metrics, graphs or paging services; an app that
    has those can read the table or poll the health URL (§8).
  - notifications to users. The gem sends alerts to whoever runs the site
    and never picks a user by itself. An app may add someone to one alert's
    recipients (a kind's `to:` is given the alert, §3), such as a device's
    owner next to the admins. Anything else for users is the app's own mail.

## 2. What's there now, and why it isn't enough

`config.alerts` (callables `->(now) { { key => message } }`) is asked by the
**replicator** every poll, and what it returns joins replication's alerts:
same table, same delay/repeat, emailed with them to replication.yml's
`alerts.to` (else the site admins), in an email titled "Replication check on
<node>". postgrid uses it for `JobHealth` (skiplock running) and
`MailIdentity` (reverse DNS, SPF).

That gives:

- **nothing without replication**: no replicator, so no checks;
- **replication's recipients for everything**: whoever watches the cluster
  gets the app's mail problems, and the app can't send them elsewhere. This
  breaks the rule above: replication.yml's `alerts.to` is for replication's
  alerts only;
- **every 30 s for every check**: a check that's slow or should be hourly
  has to keep its own clock (MailIdentity does);
- **per-node rows only**: an alert the whole cluster shares is a row on each
  node, and nobody can acknowledge it once for all;
- **no events**: something seen once by a job (a failed import, a refused
  API call) has nowhere to go but a log.

## 3. Declaring kinds

A **kind** is the part of a key before the first colon (`disk:/var` is of
kind `disk`), as replication's keys are. Each kind may be declared; an
undeclared kind takes the defaults.

```ruby
VueScaffold.configure do |config|
  config.alerts.to = -> { %w[ops@example.org] } # default: the site_email setting; [] or blank: the page only
  config.alerts.kind :mail_identity, level: :warning,  scope: :node, delay: 1.hour,   repeat: 1.day
  config.alerts.kind :jobs_stopped,  level: :critical, scope: :node, delay: 5.minutes, repeat: 4.hours
  config.alerts.kind :import_failed, level: :warning,  expire: 1.day, to: -> { User.importers.pluck(:email) }
  config.alerts.kind :copied_config, delay: 0, repeat: 0, expire: 1.day,
                                     to: ->(alert) { [ VueScaffold.site_admin_email, alert.record&.owner_email ] }
end
```

| Option | Default | Meaning |
|---|---|---|
| `level` | `:warning` | `:info` (kept and shown, never emailed), `:warning`, `:critical`. |
| `scope` | `:cluster` | `:cluster`: one alert for the whole cluster. `:node`: each node's own (the row carries the node), raised by checks that run on every node. |
| `delay` | 30 min | On this long before the first email. One cleared sooner sends nothing. `0`: at once. |
| `repeat` | 24 h | Emailed again this often while on and not acknowledged. `0`: never again. |
| `expire` | none | An event alert not raised again for this long clears itself. (A check's alerts clear when the check stops returning them.) |
| `to` | `config.alerts.to` | This kind's recipients: a callable returning addresses, with no argument or given the alert (a `VueScaffold::Alert`: its key, details, record...). Blanks and duplicates are dropped. |

`config.alerts.to` is a callable as well, so it's read when the email goes
(the site_email setting changes without a restart). Without it, the
site_email setting (`VueScaffold.site_admin_email`); blank: the page only.
Never replication.yml's `alerts.to`, and never the site admins as a list.

## 4. Raising

### 4.1 Checks

```ruby
config.alerts.check :mail, every: 1.hour do |now|
  MailIdentity.problems(now) # { 'mail_identity' => 'SPF of example.org lacks 1.2.3.4', ... }
end
```

- The block returns `{ key => message }` or `{ key => { message:, level:, details:, record: } }`.
  `details` is JSON shown on the alert's page; `record` an Active Record
  whose page the alert links to.
- A check **owns** the keys it returned. A key it no longer returns is
  cleared; keys of another check or an event are never touched by it.
- A node kind's key doesn't need to name the node: the row and its id
  already carry it (`service_down:dns` on node1 and on node2 are two
  alerts). A key that names it anyway (`service_down:node1:dns`) works the
  same, just with the node shown twice.
- `every:` at least 30 s with replication (the replicator's poll), at least
  1 min without (§5). Counted from each run's start, kept per node in the
  database (`admin.alert_checks`, a local table: not replicated), so a restart
  or a second process doesn't run a check early.
- `scope:` on the check (default `:cluster`; a key it returns of a kind
  declared with the other scope is skipped, and reported as
  `alerts_check_failed:<name>`) says where it runs: `:node` checks on every
  node, `:cluster` checks on one node only (§5.2).
- A check that raises is an alert of its own: `alerts_check_failed:<name>`
  (scope node, warning). Its keys stay as they were (a broken check doesn't
  clear everything it found before). One that took over 60 s is applied, and
  reported the same way. The alert clears when the check next runs cleanly.
- A key the check returns unchanged isn't written (no replication traffic
  every round); only a changed message, level, details or record is.

### 4.2 Events

```ruby
VueScaffold::Alert.raise!('import_failed:42', "Import of #{file} failed: #{error}", details: { file:, error: }, record: import)
VueScaffold::Alert.clear!('import_failed:42')
```

- Opens the alert, or updates the message of one already on (and resets its
  `expire` clock). Never raises: an alert that can't be written is logged,
  and the app's work goes on.
- Writes in its own transaction (a separate connection), so it holds even if
  the caller's transaction rolls back: the failure that rolled it back is
  usually what's being reported.
- A `scope: :node` kind gets this node's name; a cluster kind is one row for
  every node raising it.
- Emails go out from the next check round (§5), so `delay` holds for events too.

## 5. Who runs it

### 5.1 The round

A **round** runs the checks that are due, expires event alerts, emails what's
due (§7) and prunes history (daily). It runs:

- **with replication**: in the **replicator**, every poll, as `config.alerts`
  does today. The replicator is its own process, not a job, so an app whose
  job backend has stopped still hears about it (postgrid's `jobs_stopped`
  needs this). It's only the process the round runs in: the round reads the
  app's settings, writes the app's tables and sends the app's email, apart
  from replication's own check, and one failing never stops the other;
- **without replication**: in `VueScaffold::AlertsJob` (`CRON = '* * * * *'`,
  every minute, by skiplock's cron or another scheduler that enqueues it), and
  as `bin/rails vue_scaffold:alerts:check` for a system cron. Here a stopped
  job backend can't report itself: the docs say so, and that `/up` or an
  outside monitor covers that case.

### 5.2 Once per cluster

A **cluster** check runs on the **primary** only (replication-routing.md: the
node that's exclusive); a **node** check on every node. Emails follow the
same rule: cluster alerts emailed by the primary, node alerts by their node.

With no exclusive primary for 2 minutes (a split, a tie: replication's
`no_majority`), every node runs cluster checks and emails cluster alerts as
it sees them. Two emails in a split beat none. When the cluster heals, the
rows merge (§6.2) and the primary takes over again.

Without replication there's one node, and it's the primary.

### 5.3 Off until configured

App alerts are on when the app declares at least one check, kind or
`config.alerts.to`. Until then:

- no Maintenance > Alerts page: its menu entry exists (the model is always
  a scaffold), but its rule refuses everyone, so the menu is hidden and every
  request refused. Asked at each request, not when the class loads: an app
  configures the gem in `to_prepare`, after the gem's models load and its
  pages register (found by the vpn app: the page never registered);
- the round does nothing, so `AlertsJob` returns at once, and the replicator
  skips it;
- `d.alerts` shows nothing;
- `VueScaffold::Alert.raise!` of an undeclared kind still writes the row, so
  an app can start with events alone: a raise turns nothing else on, but the
  row is there once the app configures alerts. Docs say to declare the kind.

The tables are always there (the gem's schema is one schema); they stay empty.

## 6. Storage

### 6.1 Tables

Gem tables in the `admin` schema beside `admin.users` and the rest
(**replicated** like them), in the gem's create-schema migration (no new
migration before 1.0). Existing databases (a dev node, production) get them
by hand, then `vue_scaffold:replication:attach`.

`admin.alerts`: one row per key (per node for node kinds).

| Column | |
|---|---|
| `id uuid` | `uuid_v5("vs_alert:#{node}/#{key}")` (node blank for cluster kinds): every node writes the **same row** for the same alert |
| `key text`, `kind text` | |
| `check_name text` | the owning check's name; null for events |
| `level text`, `node text` | |
| `message text`, `details jsonb` | |
| `record_type text`, `record_id text` | the linked record (any primary key) |
| `opened_at`, `cleared_at`, `notified_at`, `acknowledged_at timestamptz` | `cleared_at` null: on |
| `acknowledged_by_id uuid` | a user (`admin.users`; deleted: null) |
| `raised_at timestamptz` | the last raise (for `expire`); a **quiet column** |
| `lock_version`, `created_at`, `updated_at` | |

`admin.alert_events`: append-only history, random ids (never collide).

| Column | |
|---|---|
| `alert_id uuid` | |
| `event text` | `opened`, `reopened`, `expired`, `cleared`, `cleared_by_hand`, `emailed`, `repeated`, `acknowledged` |
| `message text`, `node text`, `user_id uuid`, `created_at` | |

A cleared alert that opens again **reopens the same row** (`opened_at` new,
`acknowledged_at`, `notified_at` reset; event `reopened`). Rows cleared for
90 days and their events are deleted by the round once a day.

`admin.alert_checks`: when each check last ran on this node, how long it
took, its error (a local table: each node's own).

The names: `admin.alerts` beside replication's `admin.vs_alerts` (the `vs_`
tables are replication's internals; the platform's have plain names).

### 6.2 The same row from several nodes

Normally one node writes a cluster alert (the primary). In a split, both
sides may write it, and since the id is the same, replication sees one row:

- **Both opened it** (two inserts of one id): two lives of the row
  (replication.md §9.4). The later insert wins everywhere, the earlier life
  ends as a delete would, and no conflict is recorded. Found by the test
  below; the first design expected a conflict. Its history is kept: the
  events have **no foreign key** to the alert (a cascade from the ended life
  would delete the other side's events), and the round's daily pruning
  deletes them with their alert.
- **One side updated it** (its message, a clear) while the other also did:
  last write wins as for any row, and a conflict is recorded unless only
  quiet columns differ (`raised_at`, `updated_at`, `lock_version`; gem
  20dc2b6), so routine re-raises make no noise.
- **Both cleared it, or both emailed it** (two nodes running the cluster's
  checks while neither was the primary, a deploy's rolling restart): each
  stamps `cleared_at` / `notified_at` a moment apart. Those are quiet while
  both sides have a value (`quiet_when_set`, replication.md §9.7): the same
  clear, no conflict. One NULL against a value (cleared on one, reopened on
  the other; emailed on one only) is still a conflict. The event ending a
  life (cleared, by hand, expired) has one id per life (a UUIDv5 of the
  alert and its `opened_at`), so the two clears are one row in its history,
  not two 'cleared' (found in the vpn app's production).

The test: `ReplicationConflictsTest`, "the same row (one id) inserted on two
nodes at once" (on the harness's own table): one row everywhere, the later
insert's, no unique violation, no conflict.

### 6.3 Replication's alerts stay apart

Replication's alerts are **not** copied here. They stay in
`admin.vs_alerts`, on Replication > Alerts, in `d.replication`'s "Open
alerts", emailed by replication to replication.yml's recipients. The app's
Alerts page has one line pointing at Replication > Alerts when replication is
on. Neither component reads or writes the other's tables.

## 7. Emails

`VueScaffold::AlertMailer.alert_notice`, one email per recipient per round
with every alert due for them: "[Site] 2 alerts on, 1 cleared". Each
alert gives its level, node (node kinds), message, since when, a link to
its page, and a link to its record's page when it has one. From noreply, as the security notices; in the site's default
language.

Due in a round:

- **opened**: on for `delay`, not yet emailed, level not `info`;
- **repeated**: on, emailed `repeat` ago or more, not acknowledged;
- **cleared**: cleared since the last round, and had been emailed.

`notified_at` is set once the email is queued (`deliver_later`). A cleared
alert keeps it until its end is told, then it's emptied. An alert with no
recipients (`to` returning none) is the page's only: never marked emailed,
its end not told. A kind's `to` that raises is logged, and the site_email
setting used instead.

## 8. The page, the widget, the API

- **Maintenance > Alerts** (`maintenance.alerts`, order 110, right below
  Audits; icon `fa-bell`), site admins only (not a permissible model: no grants
  can open it). Open alerts first, by level then age; filters by level,
  node, open/cleared. With replication on, a line pointing at Replication >
  Alerts (§6.3).
- Actions on a row:
  - **Acknowledge**: no more repeats until it clears; shown as such.
  - **Clear**: for event alerts only. A check's alert comes back on its next
    run if it's still true, so clearing it by hand would only mislead.
  - Both are **audited** (security audit, as a setting change is), with
    who and the alert's key.
- The alert's page shows its events (the history) and the linked record.
- **Dashboard**: `d.alerts` (built-in widget), the app's open alerts by
  level, with a link to the page. `d.replication` keeps its own "Open alerts".
- **Ruby**: `VueScaffold::Alert.open` (scope), `VueScaffold::Alert.open?(key)`,
  for the app's own screens.
- **Health**: `GET /_vs/alerts/health`, for an outside monitor, as
  replication's health is: 200 with no critical alert open, else 503; the body
  only counts by level (no messages, keys or nodes: it's open to anyone who
  can reach it). Reading the alerts themselves is a site admin's, on the
  page (or the app's own API with a site admin's API token).

## 9. Moving off the old API

### 9.1 Replication: replication.yml only, records always

Today replication's alerts take app callables (`config.alerts = [...]`,
`config.critical_alerts`, `config.node_own_alerts`) and, without `alerts.to`
in replication.yml, are emailed to the site admins. Both go:

- `config.alerts = [callables]`, `config.critical_alerts` and
  `config.node_own_alerts` are **removed** (pre-release: postgrid is their only
  user and moves over in the same change). Assigning an array to
  `config.alerts` raises at boot with a message naming `config.alerts.check`.
  `Replication::Alerts.app_alerts` and `app_alerts_failed` go with them.
- **Records are mandatory**: every replication alert is kept in
  `admin.vs_alerts` (Replication > Alerts, `d.replication`) as now, opened and
  cleared, whatever replication.yml says. No setting turns that off.
- **`alerts.to` is optional**: left out, the alerts are recorded but not
  emailed. No fallback to the site admins (replication's recipients come from
  replication.yml alone). The app and the replicator each log a **warning at
  boot**, and `vue_scaffold:replication:status` shows it,
  naming the fix: "config/replication.yml (production): no alerts.to:
  replication alerts are recorded (Replication > Alerts) but not emailed; add
  `alerts: { to: [ops@example.org] }` under production:". `to: []` written
  out means "none, on purpose": no warning.
- **Forms**, as today: `alerts: { to: [...], delay:, repeat:, level: }` or the
  flat `alerts_to: [...]` (one of the two, never both).
- **A new node's deploy** is unchanged: it never stops for alerts. A copy
  inherits its source node's `alerts:` lines (`replication_yml.rb`), and the
  stage file can set them for every new node
  (`set :vs_replication_settings, { alerts: { to: [...] } }`, written as
  `jobs:` is, winning over the copied node's). A first node with neither
  starts with the warning.
- The generator's `replication.yml.example` shows the section; the runbook
  names it.

### 9.2 postgrid

`JobHealth` and `MailIdentity` are the app's, not replication's, so they
move to app alerts: `config.alerts.check :jobs, every: 1.minute, scope:
:node` and `config.alerts.check :mail, every: 1.hour, scope: :node`, with
their kinds declared (§3; `jobs_stopped` critical). They're emailed to the
site_email setting, or to `config.alerts.to` if postgrid sets one, and no
longer to replication.yml's `alerts.to`. All three production nodes'
replication.yml have `alerts:` with `to` (checked 2026-12-26), so the boot
warning won't show there.

## 10. Build steps

1. Tables, `VueScaffold::Alert` (raise!/clear!/open), kinds and settings
   object, the round (checks, expiry, prune) with tests, no email yet.
2. Emails (`AlertMailer`, due rules, recipients), the once-per-cluster rule
   (§5.2), the replicator's call, `AlertsJob` and the rake task.
3. The page, its actions and audit, the widget, the health URL; locales (en, vi,
   the rest); docs (reference.md, a "Alerts" section in screens.md).
4. Replication's side (§9.1): the old callables removed, the site-admin
   fallback removed, the boot warning (app, replicator, setup:check, status),
   the example and the runbook; the same-row test (§6.2).
5. postgrid: move `JobHealth` and `MailIdentity` over (§9.2), snapshots.

## 11. Decided

- Two components (the rule at the top). Replication's alerts are always
  recorded; their email settings come only from replication.yml, where
  `alerts.to` may be missing (a boot warning, no email). App alerts are
  optional and configured from the app.
- postgrid's job and mail-identity alerts are app alerts (§9.2).
- The old `config.alerts = [...]` is removed now, not deprecated (§9.1).
- Replication's alerts aren't copied onto the app's page (§6.3).
