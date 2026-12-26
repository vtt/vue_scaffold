# Alerts

Your app's own alerts: something is wrong, and whoever runs the site
should hear about it. The gem keeps each alert, shows it under
**Maintenance > Alerts**, emails it once it has been on for a while, emails
again while it lasts, and once more when it clears. Each alert keeps its
history.

They're **optional**: nothing of this runs until your app declares a check, a
kind or recipients. They work with or without replication. (Replication has
alerts of its own, always recorded, under Replication > Alerts, emailed as
`config/replication.yml` says. The two never mix. The design behind both:
[design/app-alerts.md](design/app-alerts.md).)

## Raising an alert

An alert has a **key**: `kind`, or `kind:detail` for one of several of a
kind (`disk:/var`, `import_failed:42`). Raise it one of two ways.

**A check** the gem runs every so often, returning what's wrong now. A key
it stops returning is cleared:

```ruby
VueScaffold.configure do |config|
  config.alerts.check(:disk, every: 5.minutes, scope: :node) do |now|
    Disk.mounts.select { |mount| mount.used > 0.9 }
        .to_h { |mount| [ "disk:#{mount.path}", "#{mount.path} is #{(mount.used * 100).round}% full" ] }
  end
end
```

A value may also be `{ message:, level:, details:, record: }`: `details` (a
hash) is shown on the alert's page, `record` is the record it's about (the
email links to its page). A check that raises becomes an alert of its own,
`alerts_check_failed:<name>`, and its alerts stay as they were. So does one
that takes over a minute (its result is applied). `every:` is at least 30
seconds.

**An event**, from anywhere in your code:

```ruby
VueScaffold::Alert.raise!("import_failed:#{import.id}", "Import of #{import.file} failed: #{error}", record: import, details: { line: 12 })
VueScaffold::Alert.clear!("import_failed:#{import.id}")
```

`raise!` opens the alert, or updates the one already on. It never raises an
error, and it holds even when your transaction rolls back. An event's alert
clears with `clear!`, by hand on its page, or by itself after its kind's
`expire`.

## Kinds

```ruby
config.alerts.to = -> { %w[ops@example.org] }  # default: the site_email setting; none: the page only
config.alerts.kind :disk,          level: :critical, scope: :node, delay: 5.minutes, repeat: 4.hours
config.alerts.kind :import_failed, expire: 1.day
config.alerts.kind :copied_config, delay: 0, repeat: 0, to: ->(alert) { [ VueScaffold.site_admin_email, alert.record&.owner_email ] }
```

| Option | Default | |
|---|---|---|
| `level` | `:warning` | `:info` (kept and shown, never emailed), `:warning`, `:critical` |
| `scope` | `:cluster` | `:node`: each node's own (its checks run on every node, the row names the node; the key needn't) |
| `delay` | 30 min | on this long before the first email; one cleared sooner sends nothing |
| `repeat` | 24 h | emailed again this often while on and not acknowledged; `0`: never |
| `expire` | none | an event not raised again for this long clears itself |
| `to` | `config.alerts.to` | its recipients: a callable, with no argument or given the alert |

A kind you don't declare takes the defaults.

## Where it runs

With replication, each node's replicator runs the checks every poll: a
cluster check on the primary only, a node check on every node. The emails
follow the same rule, so each alert is emailed once. With no primary for two
minutes (a split), every node runs and emails the cluster's checks: two
emails beat none.

Without replication, `VueScaffold::AlertsJob` does it every minute
(skiplock's cron; with another scheduler, enqueue it every minute), or
`bin/rails vue_scaffold:alerts:check` from cron. There a stopped job backend
can't report itself: watch `/up` from outside.

## The page, the widget, the health URL

- **Maintenance > Alerts**, site admins only: those on first, the most
  serious first. **Acknowledge** stops the repeats until the alert clears;
  **Clear** ends an event's alert (a check's comes back while it's true).
  Both go into the audit trail. Each alert's page has its history.
- `d.alerts` on the dashboard: the alerts on (see
  [Dashboard](actions.md#dashboard)).
- `GET /_vs/alerts/health` for an outside monitor: 200, or 503 while a
  critical alert is on; the body only counts them by level.
- In your own code: `VueScaffold::Alert.open` (those on),
  `VueScaffold::Alert.open?(key)`.

Alerts cleared 90 days ago are deleted with their history.
