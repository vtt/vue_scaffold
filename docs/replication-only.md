# Replication alone

An app that wants only the multi-master replication (docs/design/replication.md),
with nothing of the admin platform, requires the gem this way:

```ruby
# Gemfile
gem 'vue_scaffold', require: 'vue_scaffold/replication_only'
```

It's for an app with its own sign-in (Devise, say), cookie sessions, its own
asset setup (importmap) and no ActionCable. It needs only
`config/replication.yml` (docs/design/replication.md §3.1) and, if it isn't
`vs_peer`, the peer role's name:

```ruby
# config/initializers/vue_scaffold.rb
VueScaffold.configure do |config|
  config.replication_role = 'vs_peer_identity' # several apps on one PostgreSQL server: one role each
  config.parent_mailer = 'ApplicationMailer'   # the alert emails' base class
end
```

## What it loads

- `VueScaffold.configure` and `VueScaffold::Replication`: setup, join,
  the replicator, claims (§10), routing and `on_primary`
  (replication-routing.md), replicated jobs (§14).
- A Railtie, `VueScaffold::Replication::Railtie`, the same one the whole
  platform uses:
  - the health endpoint, `GET /_vs/replication/health` (§15);
  - unique values claimed across the cluster before a save (`Claiming`),
    refusals recorded, and row locks outside `on_primary` watched;
  - the models' replication declarations (`vs_local_columns`,
    `vs_unique_after_the_fact`, `vs_column_group`, ...);
  - `on_primary` refused (`NotExclusive`) or cut off (`PrimaryLost`): a 503
    with the message;
  - jobs: `vs_wait_settled`, `vs_replicated`, `vs_cron`;
  - at boot, the warning when the alerts are emailed to no one, and the check
    that this is still the database the node was made in (§12.3).
- The `vue_scaffold:replication:*` tasks, and `db:migrate` running with
  capture off, then attaching (§13).

## What it leaves out

No migration (`admin.*` tables of the platform: users, sessions, audits,
settings...), routes, models, session store, translations or
`available_locales`, menus, help pages or view helpers; none of the admin
tasks (`vue_scaffold:admin`, `audit_columns`, ...). It doesn't require
vite_rails, activerecord-session_store, activerecord-import, jwt, rotp or
ActionCable (bundler still installs them: they're the gem's dependencies).

Replication's own tables and functions (`admin.vs_*`) are installed by
`rake vue_scaffold:replication:setup`, as with the whole platform.

## Differences from the whole platform

- **Alert emails** (`alerts: { to: [...] }` in replication.yml) use the gem's
  templates, sent from the mailer's own default `from:` (config.parent_mailer's),
  else `noreply@` the host of `config.action_mailer.default_url_options`, under
  the app's name. They point at `rake vue_scaffold:replication:status`, there
  being no Replication pages.
- **Conflicts** (§9.7) stay in `admin.vs_conflicts` (the status task counts
  them): there's no audit trail to note them in, no recycle bin and no users
  to email.
- **Applied changes** run the models' `vs_on_replicated` hooks (§9.8); there are
  no open pages to tell.
- **The app's own alerts** (docs/alerts.md) are the platform's: the replicator
  doesn't run them.
- Messages (`on_primary` refused, a claim that couldn't be checked) are in
  English unless the app translates `replication.not_exclusive`,
  `replication.primary_lost` and `replication.claim_busy`.

## Deploying (capistrano)

The gem's deploy tasks (`vue_scaffold/capistrano/...`) work the same. A node
copied from another joins after the deploy; its job workers are then
restarted, whatever the backend (Solid Queue too), so their schedules and
process rows are made in the database as joined:

```ruby
# config/deploy.rb
set :vs_job_services, %w[identity-jobs] # the job workers' systemd units (Solid Queue in Puma: the app's unit)
```

One mode per app: requiring both `vue_scaffold` and
`vue_scaffold/replication_only` is an error.
