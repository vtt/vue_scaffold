# Replication (design)

Status: **draft for review**, nothing built. An optional vue_scaffold module for
**multi-master replication**: several copies of an app, each with its own
PostgreSQL, all taking reads and writes, kept in step by the app itself.
Conflicts are settled by **last write wins, per column**. The nodes are joined by
a **WireGuard mesh** and write to each other's PostgreSQL directly over it. The
app is configured in YAML: no standbys, no failover tooling, no PostgreSQL
extension, no PostgreSQL exposed to the internet.

Only the concept comes from [pg_lww_sync](https://github.com/vtt/pg_lww_sync):
changes captured by triggers into a log, per-column last-write-wins. Its
mechanisms (changesets copied into peers' tables and applied later by a consumer,
delivery status per row, one routing primary) are not used.

It is a feature of the gem: any host app turns it on with a YAML file and, where
its own data needs it, a few model declarations. Nothing in the gem knows about a
particular app; how an app uses it is that app's own document. The examples use
three nodes in three data centres (`fsn`, `hel`, `ie`), 25–45 ms apart.

## 1. Goals and non-goals

**Goals**

- Every node serves its own users from its own database at local speed, reads and
  writes: horizontal scale across sites, not one primary with idle copies.
- Deploy and it works: after a one-time server setup (§3.2) the YAML names the
  node, its mesh address and a seed; a new node starts from a copy of a live
  node's database (made with the usual tools) and receives only what came after.
- Any node may be down or cut off for as long as it takes; the others never wait
  for it, and it catches up when it's back. Two sides of a split both keep working
  and merge when they reconnect (§11).
- Every node ends up with the same data, whatever order changes arrive in, by
  deterministic rules; every conflict is recorded.
- Rolling deploys: nodes on different migrations for a while lose nothing.
- Off by default; a single-node app pays nothing.

**Non-goals**

- Strong consistency. Changes reach the other nodes about one round trip after
  commit, or when a partition heals. Locks are not cluster-wide (except inside
  `on_primary` blocks, [replication-routing.md](replication-routing.md)). The
  exception is unique indexes, checked with every live node before saving (§10).
- Replicating DDL. Migrations run on each node as today.
- Setting up the network. The WireGuard mesh is the servers' (a checklist, §3.2,
  checked by the gem at boot).
- Copying databases. Taking and transferring a copy for a new node is the
  operator's job (§12.2); the gem turns the copy into a node.
- Replicating files on disk. vue_scaffold keeps files in rows, so they replicate;
  caches and files an app writes to disk don't.

## 2. The model

The rest of the design follows from five rules.

1. **A row is a set of columns, each with its own version.** A version is a
   hybrid logical clock value (§5): the time of the write that set it, and the node.
   A change says "these columns got these values at this version". Applying it
   means: for each column, keep whichever version is newer. That operation gives
   the same result in any order and when repeated, so nodes converge even when
   changes arrive late, twice, or by different routes. Order matters only for
   foreign keys and transactions, and those are handled explicitly (§9).
2. **The node that makes a change delivers it.** After commit, its replicator
   applies the change directly in every live peer's database, one call per batch
   (§7). There's no inbox on the receiving side to be applied later.
3. **The receiver's database is the truth about what it holds.** Its positions
   are updated in the same transaction as the data and returned with every apply;
   the sender's record of them is a cache, corrected by every reply.
4. **Changes are kept for at least `keep` days (default 7), and until every node
   has them.** The minimum lets a new node come online from a recent snapshot of a
   live node and then apply only the changes made after it. Waiting for every node
   means a node that's away, for however long, gets the changes it missed when it's
   back, not a snapshot. Snapshots are only for new nodes and lost databases.
5. **A database is never restored from a backup into a running cluster.** A lost
   node copies a live one (§12.3). Backups are for when every node is lost, and
   then the cluster restarts from one of them.

## 3. Configuration

### 3.1 The app

```yaml
# config/replication.yml (per environment)
production:
  node: fsn                         # this node's name: [a-z0-9_]{1,32}, unique in the cluster
  address: 10.77.0.1                # its PostgreSQL on the mesh (host[:port]; database: the app's own)
  password: <%= Rails.application.credentials.replication_password %>  # the vs_peer role's, the same on every node
  seeds: [ 10.77.0.2 ]              # one or more nodes to join through; the rest are learned
  # optional
  keep: 7d                          # changes kept at least this long, for new nodes (§7.6)
  alert_after: 1d                   # a peer away this long is alerted on (nothing is dropped)
  jobs:                             # §14
    owner: fsn                      # default owner for `vs_replicated owner:` jobs
```

- **Membership is data.** `admin.vs_nodes` (replicated like the app's tables)
  holds each node's name, origin number, address (host, port, database; never a
  password) and state (`active`, `gone`). A new node registers through a seed
  (`vs_register`, a write of the seed's); every node learns of it by replication,
  and each replicator starts a sender for it within 30 s. (Two nodes joining at
  the same moment through two different seeds could take the same origin number;
  the unique claims of phase 4 will close that.)
- **Moving a node** to another server or provider: its mesh address stays; the
  new server gets its WireGuard key and the others' WireGuard picks up the new
  public IP from the first handshake. Moving the database itself is §12.3.
- `database.yml` is untouched: the app's queries only touch its own database.
- **Replication alone**: an app wanting nothing of the admin platform requires
  `vue_scaffold/replication_only` (docs/replication-only.md).
- **Every node has the same secrets**: the same `config/credentials` and master key,
  so the same `secret_key_base` (a signed session cookie from one node is valid on
  another after a failover) and the same Active Record encryption keys (an
  encrypted column written on one node is readable on the others). The gem checks
  at boot by comparing a digest of each with its peers (`vs_hello`).

### 3.2 The servers (once per node)

1. **WireGuard**: an interface with the node's mesh address (`10.77.0.1/24`), a
   `[Peer]` for every other node (public key, public `Endpoint`, `AllowedIPs` its
   mesh address, `PersistentKeepalive = 25`, a preshared key), MTU 1420. The WireGuard UDP port
   (51820) open in the provider's firewall: the only public port this needs.
   The preshared key (`wg genpsk`, one per pair of peers, the same on both
   ends) is mixed into every handshake: recorded mesh traffic stays sealed
   should Curve25519 be broken later (NSA, CISA and NIST named it at risk on
   2026-12-30; NIST disallows it after 2027: harvest now, decrypt later).
2. **PostgreSQL** listening on the mesh address too
   (`listen_addresses = 'localhost,10.77.0.1'`) and one `pg_hba.conf` line:
   `host <database> <the replication role> 10.77.0.0/24 scram-sha-256`
   (`vs_peer` unless the app sets its own, 3 below). No TLS: WireGuard
   encrypts and authenticates the link.
3. **The `vs_peer` role**: `bin/rails vue_scaffold:replication:setup` creates it when the
   app's database user may create roles; otherwise it prints the SQL to run.
   Its name is `config.replication_role` (`vs_peer` by default), the same on
   every node of an app. A role is the PostgreSQL server's, shared by every
   database there: apps sharing a server each set their own (`vs_peer_shop`,
   say), so each has its own password (another app's setup would otherwise
   change it under the first), the functions of §7.1 granted in its own
   database to its own role alone, and its own `pg_hba.conf` line
   (`host shop_production vs_peer_shop 10.77.0.0/24 scram-sha-256`). The
   Capistrano tasks (`replication:pgsql`'s line, the role a copy's grants
   need) take it from `:vs_replication_role`, by default read from the app's
   initializers (Capistrano doesn't boot Rails), else `vs_peer`; one set in a
   way that can't be read without running Ruby (from ENV, say) stops them,
   asking for the setting in `deploy.rb`. A line or role of another name (an
   earlier `vs_peer`) is left as it is.
   Everything else replication keeps is the database's own (its `admin`
   schema, the node's identity, which includes the database's OID, advisory
   locks, notifications, the clock offset), so the apps' nodes never mix.
   Renaming it on a running mesh: on every node, `replication:setup` (the
   new role, its grants), the `pg_hba.conf` line, then the app restarted;
   the old role's grants go with `DROP OWNED BY` and `DROP ROLE` when no node
   uses it.
4. **NTP**: chrony, synchronised, the provider's source first (§5.2).

A node behind NAT, with no port open, starts its tunnels to the public nodes
itself (they keep no `Endpoint` for it; its keepalive holds the NAT's mapping
open), and reaches another NAT'd node through a public one that forwards
between them (its relay); if the relay is down, changes still reach it through
the other nodes (§7). At least one node must be public.

PostgreSQL on another server behind the node (the node reaches it; the other
nodes and the operator only through the node): the node forwards PostgreSQL
arriving on its mesh address (port 5432 only) to it, rewriting the source to
its own address there, so the database server needs no WireGuard and no route
back; its `pg_hba.conf` line names the node's address
(`host <database> <the replication role> <node's address>/32 scram-sha-256`). The node's own
replicator reaches it the same way. `address` in replication.yml stays the
mesh address. Its clock matters most: the database stamps each change (§5).

**With Capistrano** (`bin/rails g vue_scaffold:replication`: the example
settings, and `require "vue_scaffold/capistrano"` in the Capfile), each node a
server with `vs_node:` and `mesh:` (and `nat: true`, `relay:`, `endpoint:`,
`ntp:`, `db: { host:, port:, ssh: }`, `mesh_ssh_port:` (its sshd's own port, for a new node's copy over the mesh, when Capistrano reaches it through another machine's forward: else Capistrano's port when sshd listens on it there, else 22) as needed; a `db:` server is reached
with its node as SSH jump host, and isn't a server of the stage): `replication:mesh:plan` shows every node's WireGuard
config, `replication:mesh` sets it up (each private key made and kept on its
server; each pair's preshared key made on one end and copied to the other by
scp through the deploy machine's memory, never on a command line or in the
log, kept root's at `/etc/wireguard/psk-<peer>.key`, filled into `wg0.conf`
on the server; a gone peer's deleted) and pings across the mesh
(`replication:mesh:check` also names any peer without a preshared key;
`replication:mesh:rotate`, `PAIR=a,b` or every pair, makes new ones), `replication:chrony` and
`replication:pgsql` do 4 and 2. The replicator's service is stopped just
before a deploy migrates (after a new node's copy, so the nodes keep
replicating while it's made) and started when it ends; a deploy that stops
on the way, an `abort` included (it skips `deploy:failed`), starts it again
as it exits (`replication:start/stop/status`); the
service itself (a systemd unit, its sudo rule) is the app's, as its servers
run things.

**A deploy sets up the nodes.** `cap <stage> deploy` looks at every node of
the stage before migrating, and makes the first node, or copies and joins a
new one, by itself (§12.2); the mesh, chrony and pgsql tasks run first when a
node is new. Adding a node is adding its line to `config/deploy/<stage>.rb`
and deploying. `cap <stage> replication:nodes` shows what a deploy would do
with each node, touching nothing.

**Root commands.** The tasks that change a server (WireGuard, chrony,
PostgreSQL's settings, the copies) run as root through `sudo -S`, answered
with the deploy user's password when sudo asks for one: typed once a run
(nothing echoed) or taken from `VS_SUDO_PASSWORD`, and tried on every server.
A server that refuses it is asked again, naming the server (sudo gives three
tries), and that answer is kept for it. The password never goes on a command
line or into a log, and under `NOPASSWD` nothing is asked. The app's own
Capistrano tasks can share it, so a deploy asks once:

```ruby
require 'vue_scaffold/capistrano/sudo' # (loaded by vue_scaffold/capistrano)

execute :sudo, *VueScaffold::CapistranoSudo.args('apt-get -y install wireguard')
capture :sudo, *VueScaffold::CapistranoSudo.args('wg pubkey < /etc/wireguard/private.key')
execute :sudo, *VueScaffold::CapistranoSudo.args('psql -Atc "SELECT 1"', user: 'postgres')
```

The generator's sudo rule (`bin/rails g vue_scaffold:replication`) names
exact commands: sudo-rs (Ubuntu 25.10 on) refuses wildcards.

**Servers in containers** (LXC: Proxmox's, say) work, with three differences
the tasks take care of and report:

- **WireGuard.** Ubuntu's AppArmor profiles for `wg-quick` and `wg` break
  them in a container (`wg-quick` crashes, even for `--help`; `wg` sees no
  interface, so `wg syncconf` silently does nothing and a rebuilt peer's new
  key never reaches the others). `replication:mesh` disables each profile
  where it finds that (`/etc/apparmor.d/disable/`), checks again, and stops
  the deploy if `wg` still sees no interface that `ip link` lists.
- **The mesh check.** A container may deny unprivileged ping ("missing
  cap_net_raw"): `replication:mesh:check` then opens a TCP connection to the
  peer's port 22 across the mesh instead. Connected or refused, the peer
  answered; the result says `tcp`.
- **The clock.** A container shares its host's clock, and chronyd won't run
  in it: `replication:chrony` leaves it to the host and checks the kernel's
  synchronized flag instead, warning when the host isn't synchronized (set up
  NTP, chrony, on the host).

At boot the gem checks what it can (its own address reachable as `vs_peer`, each
known peer reachable, clock offset) and reports what's missing on the status page
and in the log.

## 4. What is replicated

| Kind | Default |
|---|---|
| Tables with a single `uuid` primary key `id` (vue_scaffold's UUIDv7) | replicated |
| Partitioned tables | replicated (trigger on the parent covers new partitions) |
| Tables without a uuid `id` | local, warned at boot |
| The gem's replication tables, `schema_migrations`, `ar_internal_metadata` | local |
| The job backend's tables (skiplock, Solid Queue...) | local; replicated jobs live in `admin.vs_jobs` (§14) |
| Models declared `vs_local_table` | local |
| Columns declared `vs_local_columns` | each node keeps its own (§9.6) |

The gem refuses to start when a replicated table has a foreign key to a local one.

What an app declares, all optional, in its code (`Replication::Declarations`):
facts about the code, the same on every node, committed and deployed with it.
`config/replication.yml` holds only the node's own facts (above); it refuses
these lists. (They were once there: each node's file copied by hand, so they
drifted. postgrid's dev node lacked the whole list for days, its Office 365
sync refused every five minutes.)

```ruby
class NodeCache < ApplicationRecord
  vs_local_table                                          # §4
end
class Folder < ApplicationRecord
  vs_local_columns :unread_count, :total_count            # §9.6
end
class Event < ApplicationRecord
  vs_column_group :starts_on, :ends_on                    # §9.2 (multi-column CHECKs are groups anyway)
  vs_jsonb_whole :layout                                  # §9.3 (other jsonb columns merge by key)
  vs_quiet_columns :touched_at                            # §9.7 (differing alone: no conflict; updated_at, lock_version always)
  vs_quiet_when_set :closed_at                            # §9.7 (the same while both sides have a value; one NULL: a conflict)
end
class Membership < ApplicationRecord
  vs_unique_after_the_fact :index_memberships_on_group_id_and_user_id  # §10
  def self.vs_on_replicated(changes) = ...                # §9.8: { created:, updated:, deleted: } ids
end
# a table without a model (an initializer):
VueScaffold::Replication::Declarations.declare('app.links', unique_after_the_fact: %w[index_links_on_a_and_b])
```

The gem declares its own tables (sessions, trusted devices, passkeys,
translations: random or per-request values where a claim would cost a round
trip). Attaching (`prepare!`) reads the declarations and refuses one that
names nothing in the database (a typo, an index a migration renamed), as does
the tests' check (§10, `WriteCheck`).

## 5. Clock

A **hybrid logical clock** per node: `(physical ms, counter, origin)`, packed in a
`bigint` so versions are 8 bytes and compare as numbers: 43 bits of milliseconds
since 2025-01-01 (278 years), 10 bits of counter (1,024 writes per ms; beyond, the
clock borrows the next ms), 10 bits of origin number (1,024 node incarnations over
the cluster's life; numbers from `vs_nodes`, never reused).

- A local write takes `max(now, last + 1 tick)`; applying a change moves the local
  clock past the change's, so a write made after seeing another always compares
  later, even with a slow clock.
- Comparison is numeric; the origin number breaks exact ties the same way
  everywhere.

### 5.1 What the clock decides, and what drift does to it

- **Writes made one after another are never affected by drift.** A node that has
  seen a change stamps its own later writes after it, whatever its clock says. A
  user editing what another just changed always wins.
- **Only concurrent writes are compared by clock**: two writes to the same column
  where neither node had seen the other's, within the delivery delay (~50 ms) or
  during a split. A node whose clock is off by *d* can only flip conflicts between
  writes made less than *d* apart in real time: off by 10 s, two edits a minute
  apart still come out right; two edits 3 s apart may not. A fast node wins those,
  a slow one loses them (and keeps a duplicate unique value, since the first keeps
  it, §11.2). Both results are values someone chose.
- So ordinary drift (milliseconds) doesn't matter: two edits within the same few
  milliseconds have no meaningful order anyway. What matters is a **broken clock**
  (a stopped time service, a VM paused and resumed, a bad step): seconds or more.
- **The floor: a node never stamps earlier than a peer it measured ahead.**
  Each node follows the furthest-ahead active peer's clock as last measured
  (§5.3): `vs_now()` (and the triggers' copy of it) is this node's clock plus
  `vs_state.clock_lead_ms`, how far that peer was ahead (0 when none is 100 ms
  or more ahead; an hour at most: beyond, the fault alert stands and the rest
  is the broken clock's). So a write here after the measurement compares later
  than the peer's writes up to then, wherever its clock is, even ones still to
  arrive (it was cut off since: its last measurement is kept). Only a clock
  that went wrong after the last measurement (during a split) still flips
  conflicts, and §5.4 marks those. Peers measure each other's own clock
  (`vs_clock()`, the floor left out): measuring the floor, each node would
  follow the others' following and creep ahead by the measuring error. A clock
  put right is measured again and the floor drops back; a row's versions still
  only go up (`vs_next`, the row's newest + 1). Found by the soak: a primary
  5 minutes ahead, cut off, its last `on_primary` writes arriving after the
  new primary's and winning, the new primary's counter put back.

### 5.2 Keeping clocks right

- **NTP is required** (§3.2): chrony, with the provider's own source as the first
  one (AWS: `169.254.169.123`, served by the host itself; Hetzner:
  `ntp.hetzner.com`, inside its network), so it usually stays reachable when the
  sites are cut off from each other. Without any source, chrony keeps correcting
  for the clock's measured drift rate: milliseconds per hour, not seconds.
- **Boot check**: a time service running and synchronised (`chronyc tracking` or
  `timedatectl`), reported like the other setup checks.

### 5.3 Measuring, between live nodes

Every `vs_hello` and `vs_apply` reply carries the peer's current time; with the
round trip, the replicator estimates each peer's offset (to within half the round
trip, a few ms) all the time, which beats asking the local NTP daemon whether it
thinks it's right.

| Offset from the others | |
|---|---|
| over 100 ms | warning on the status page |
| over 1 s | alert |
| over 60 s | alert as a fault; changes still applied (refusing them would split the cluster) |

The offset is measured against the others' median, so the node that's wrong is
the one flagged.

As built (`Replication::Clock`): measured on hellos only. `vs_hello` returns
the peer's `vs_clock()` (its own clock, `vs.clock_offset_ms` included, the
floor of §5.1 left out), read halfway through a quick call: offset =
its clock minus the call's midpoint, within half the round trip. (`vs_apply`
returns it too, but reads it after its work: a link slowed since the last
hello would pass for a clock off, so applies aren't used.) A sender says hello
at least once a minute while delivering, so a busy peer is measured too. The
offset is against this node's database clock (measured on every hello), not
the replicator host's, so a database on its own server is measured right.
Kept per peer in `admin.vs_peer_status` (`clock_offset_ms`, `clock_rtt_ms`,
`clock_at`); a round trip over 500 ms isn't kept. The node's own offset: minus the median of {0} and its peers' offsets
measured in the last 5 minutes (with an even count, the middle two
averaged); two nodes only: the whole gap, both flagged, since which is wrong
can't be told. Alerts `clock` (over 1 s) and `clock_fault` (over 60 s); the
Nodes page shows each peer's offset and this node's (a warning over 100 ms),
and so does `vue_scaffold:replication:status`. Nothing measured lately (all
peers cut off): nothing said.

### 5.4 During a split, and after

Offsets can't be measured across a split, and a node can't correct its timestamps
afterwards (nobody knows how far off it was at each moment). So the design makes
the bad case visible:

- **While cut off**, the replicator records the local time service's state every
  minute in `admin.vs_clock_log` (synchronised or not, its estimated offset, its
  source).
- **On reconnecting**, the first `vs_hello` measures the offset **before** the
  backlogs are exchanged. Over 1 s: the node is flagged ("clock off by 10 s on
  reconnecting; conflicts from this split between writes less than 10 s apart may
  have been decided the wrong way"), with its clock log for the split (synchronised
  throughout, or lost sync at a given time). The conflicts recorded while merging
  that split are marked the same way in `vs_conflicts`, so an admin knows which to
  check.
- The merge itself goes ahead: holding it back would keep the sides apart and make
  more conflicts, not fewer.

As built: the replicator logs `admin.vs_clock_log` every minute while a peer
hasn't answered for a minute (`chronyc -c tracking`: synchronised, source,
chrony's own offset; else `timedatectl`'s NTPSynchronized; else nothing known;
and the database's clock against the replicator host's), kept 30 days. On
connecting to a peer silent for over a minute, the first hello measures its
clock before anything is delivered; clocks 1 s or more apart are recorded in
`admin.vs_clock_events` (the split's start: the peer's last answer before;
the offset; what the clock log says of this node's time service meanwhile),
and the alert `clock_split:<peer>` stays on for a day, on both sides (a pair
can't tell which clock was wrong; the `clock` alert, if still on, does). Every
minute the conflicts recorded here from the split's start to an hour after
reconnecting are marked (`vs_conflicts.clock_note`, on the Conflicts page)
when the two writes' versions are closer than the offset (`overwritten`
records the lost write's version, `lost_version`; `edit_lost_to_delete` both),
or always when the versions aren't known (`unique_loser`, older rows).

## 6. Capturing changes

The log is written on every write of the app, so it's designed to cost as little as
possible: no values that didn't change, large values not copied at all, a few
dozen bytes per row otherwise, and pruning that's a `DROP` rather than a `DELETE`.

### 6.1 The triggers

Two triggers on every replicated table, their functions **generated per table**
when the table is attached (§13), with the table's columns written out, so they
compare and copy them without dynamic SQL; regenerated after migrations:

- `zz_vs_replicate`, `BEFORE` each row (named to run after the table's other
  BEFORE triggers, so it sees the row as it will be written): stamps the write's
  version on the row (§6.4);
- `_vs_log`, `AFTER` each row (named to run before the app's AFTER triggers, so
  a row is logged before what its write sets off): writes the change to the log.
  After, because only then is it known what really happened: an upsert's
  `BEFORE INSERT` fires even when the row exists and the statement updates it
  instead, or does nothing.

What is logged:

- **INSERT**: every replicated column.
- **UPDATE**: only columns whose value changed (`IS DISTINCT FROM`); for a column
  group (§9.2), all its columns when any changed. Nothing changed, nothing logged.
- **DELETE**: the id.
- It stamps the write's clock into the row's versions (§6.4).
- While a peer's change is being applied (`vs.applying` set) it logs nothing (the
  apply logs it, §7.4) and enforces §9.9.
- It refuses every write while the node isn't writable (`VS503`, §12.3).

Capture is in the database, so every writer is covered: Rails, raw SQL, other
programs on the same database, except what §6.5 lists.

### 6.2 Small values in the log, large values by reference

- A changed value **smaller than 2 KB** (configurable) is copied into the log.
  That's nearly every value: names, flags, dates, ids, short text.
- A changed value **of 2 KB or more** (a message body, a file in `__vs_data__`, a long
  document) is **not copied**: the log records only that the column changed. The
  replicator reads it from the row when it sends the change (§7.4). It's stored once,
  in the table (where PostgreSQL compresses it), and travels once.
- Reading it later is correct because merging is per column with versions: the
  replicator sends the row's current value **with its current version**. If the
  column has changed again since, the current version is newer than this change's;
  the value is skipped here, because the later change has its own log entry and
  carries it. If the row is gone, the delete follows in the log. A receiver
  therefore never gets a value that isn't the one this change wrote or a later one.
- Large values are never part of a column group, a key or a foreign key (the gem
  checks), so sending one a moment early or skipping it can't break a constraint.
- **Binary diffs** for large values that change in part (a long document edited a
  little): later, as an optimisation (§18, phase 7). Inserts, which are most large
  values (an attachment is written once), have nothing to diff against. The design leaves
  room for it: the replicator asks the receiver for block hashes of its copy and sends
  only the blocks that differ (rsync's method), so it works whatever version the
  receiver holds, and the receiver rebuilds the value with `overlay` on `bytea`.

### 6.3 The log

Local tables, written by the trigger and read by the replicator:

`admin.vs_changes`, one row per row change, about 40 bytes plus the small values:

| Column | |
|---|---|
| `origin` | `smallint`: the origin number (§6.6) |
| `xid` | the origin's transaction (`xid8`) |
| `n` | `int`: order within the transaction |
| `tbl` | `smallint`: the table, from the local `admin.vs_tables` (name ↔ number) |
| `id` | `uuid` |
| `op` | `I`, `U` or `D` |
| `clock` | `bigint`: the write's version |
| `cols` | `smallint[]`: the changed columns (local column numbers) |
| `vals` | the small values (in the same order; NULL in place of a large one) |

Table and column numbers are local (they may differ between nodes after different
migration histories); the replicator sends names, the receiver maps them back.

`admin.vs_transactions`, one row per transaction: `(origin, seq)`, `xid`, `size`,
`schema` (the origin's latest migration), `at`.

Pruning (§7.6) deletes what every node has. (Partitioning them by day, so pruning
drops whole partitions, is planned once logs grow large enough to need it.)

**Commit order without gaps.** A sequence number taken during a transaction isn't
commit order: T1 takes 10, T2 takes 11 and commits first; a sender that has sent "up
to 11" would skip 10 for good. So `seq` is stamped **at commit**: a deferred
constraint trigger, once per transaction that logged a change, takes a
transaction-scoped advisory lock, takes `nextval` and inserts the transaction's one
`vs_transactions` row. The lock is held until the commit completes, so seq N is
visible before N+1 can be stamped. Cost: one row per transaction, and commits that
changed replicated rows serialized for microseconds. The same trigger sends `NOTIFY
vs_committed`, which wakes the local replicator.

**Bulk writes (measured, phase 1).** Capture costs about as much as the write
itself: on a raw `INSERT ... SELECT` of 100,000 rows, 3.9 µs per row without it,
10.6 with the versions stamped, 17.4 with the log written too. Through the app's
models (validations, audits; about 5 ms a save) the difference is within the
noise of the measurement. A statement-level trigger writing the log from
transition tables was tried: about 3–5 µs per row less on raw bulk inserts, more
on the row-by-row writes an app makes (a trigger per statement), and a trap (a
plan cached for a bulk statement's transition tables, reused for one row, made
single updates 150 ms). Row triggers are kept.

### 6.4 Versions on the row: `__vs_sync__`

A column added to each replicated table, hidden from scaffolds, forms, exports and
audits, holding the row's versions compactly: one **base version** (the insert's, or
the last write that set every column) and only the columns (or groups, or merged
jsonb keys) whose version differs from it. Most rows (a mail, an audit) are written
once and carry 8 bytes; a row edited here and there carries a few column versions.
Kept on the row so data and versions change atomically and a copy of the database
(§12.2) carries them.

### 6.5 What the gem doesn't cover

Outside the gem's scope; the guide says so plainly, so an app doesn't do these on
replicated tables unless it knows what it's doing:

- **`TRUNCATE`** fires no row triggers, so the other nodes never learn the rows are
  gone: the table differs between nodes for good. Delete the rows instead, or keep
  the table local. (Typical users: test helpers, maintenance scripts.)
- **`session_replication_role = replica`** turns off all triggers (some bulk loaders
  and `pg_restore` options set it): writes made so stay on one node.
- **Dropping a partition** (`DROP TABLE` / `DETACH`) isn't captured. The gem's own
  audit retention drops whole months; that's node-local maintenance that every node
  does for itself on the same months (the same `retention` setting everywhere), like a
  migration. An app pruning its own partitioned tables does the same.
- **Optimistic locking** (`lock_version`) only protects against a concurrent edit on
  the same node; two nodes may both accept an edit from the same version, and §9
  merges them.
- **Changing a row's `id`**: the id is how nodes find a row; the others would keep
  the old one.
- **Sequences.** The gem's requirement is a `uuid` primary key `id` (§4): UUIDs need
  no coordination. A sequence can't be kept in step across nodes that each take
  writes, so tables keyed by `bigint` are local, and any other column filled from a
  sequence (an invoice or ticket number) is numbered separately on each node: two
  nodes hand out the same number. Such a column must be made unique (then it's
  claimed across the cluster, §10, and a clash fails instead of duplicating) or
  numbered per node (with a node prefix).

### 6.6 Origins

An **origin** is a node incarnation, shown as `fsn/1`: the node's name and a number
that changes each time the node starts over from a copy (§12), stored as a number
assigned in `vs_nodes`. Each node's log holds its own transactions and those it
received (§7.5).

## 7. Delivering changes

### 7.1 The replicator and its connections

Each node runs a **replicator** (`bundle exec vs-replicate`, its own process like
skiplock's). To every other node's PostgreSQL, over WireGuard, as `vs_peer`, it
keeps:

- **one connection for delivery** (its own changes and relayed ones, §7.5);
- **a small pool for claims** (2–4 connections, §10).

Puma and job processes never connect to peers; they reach their replicator over a
local Unix socket (claims). TCP keepalives on every connection
(idle 10 s, interval 5 s, 3 probes, `tcp_user_timeout`), `statement_timeout` on
claims 2 s; a broken connection is reopened at once, then with backoff. A peer
whose connections can't be opened is **down** for this node until they can.

**The replicator never ends on an error** (as built). Its main loop, its
listener and each peer's sender rescue every error, its own database's
included (the server down, restarting, or a bug): it's logged (a bug's
backtrace once while it repeats), recorded on the status page where it's a
peer's, and tried again on the next poll or after the backoff. A listener or
sender thread found ended anyway is started again by the main loop. Only a stop
(TERM, INT) or the process killed ends it; systemd's restart is the last
safeguard, not the way faults are handled. (Found by the soak test: a node's
server down at a tick ended its replicator, and nothing it held went out until
it was started again; a join waiting on its registration reaching every node
waited for ever.) Claims (§10) treat any failure asking a node, a bug
included, as that node down.

**What a peer may do.** `vs_peer` has no table access. It may call only these
functions (`SECURITY DEFINER`, in the gem's schema):

| Function | |
|---|---|
| `vs_hello(epoch, origin)` | the receiver's epoch, origin, state, schema, positions (§7.3, §12.3) |
| `vs_apply(epoch, batch, blobs)` | apply a batch of transactions (§7.4) |
| `vs_claim_grant(...)`, `vs_claim_withdraw(...)`, `vs_record_exists(table, id)` | claims (§10) |
| `vs_register(node, address, port, database)` | joining (§12.2) |

### 7.2 One write, end to end

A user saves a record on `fsn`; `hel` is up, `ie` is down.

1. The transaction commits on `fsn`. The trigger wrote the change to the log in
   the same transaction: it can't be lost.
2. The commit's `NOTIFY` wakes `fsn`'s replicator. For each live peer it reads the
   transactions after that peer's position for `fsn/1` and calls `vs_apply` on the
   peer with them.
3. On `hel`, that call applies them in one transaction (§7.4), commits, and returns
   `hel`'s positions.
4. `fsn` records the reply in `admin.vs_peer_positions`. `ie` is down: its position
   stays where it was, and the change stays in `fsn`'s log.
5. When `ie` is reachable again, `fsn` sends it everything after its position, in
   order, in batches. New changes queue behind the backlog for `ie` only; `hel`
   isn't held up by it.

Latency: one round trip after commit (25–45 ms between the example sites) plus the
apply.

### 7.3 Positions

- **The receiver's**: `admin.vs_positions`, `origin → (seq, n)` applied here,
  written in the same transaction as the applied changes. This is the truth.
- **The sender's record**: `admin.vs_peer_positions`, `(peer, origin) → (seq, n)`,
  plus the peer's own latest seq at that moment. One row per peer and origin, not a
  flag per change: a 250,000-row import costs one row update per batch, not
  250,000 per peer.

The sender sends from its record. Every `vs_apply` reply carries the receiver's
positions for every origin, and the record is set to them: if the receiver is
ahead (a reply was lost, or it got the changes by relay), the sender skips
forward; if it's behind, the sender goes back (that can only mean a restored
database, which is stopped earlier, §12.3, so it's also flagged). On (re)connect,
`vs_hello` gives the same information before the first batch.

### 7.4 `vs_apply`

The sender builds a batch from its log: the transactions in order, their changes
with table and column names, the small values from the log, and the large values read
from the rows (§6.2). `batch` is `jsonb`; large values go in `blobs`, a `bytea[]`
parameter sent in PostgreSQL's binary format, so a 20 MB attachment travels as 20 MB,
not as 27 MB of base64 inside JSON. Small values go out as the log holds them,
each value's own JSON text, never decoded into Ruby objects on the way: a
decimal number passed through a Float would lose a numeric's digits past ~15
and its scale (`1.10` → `1.1`), and change a jsonb number's text (found in
production: jsonb's `-0.100000` arrived as `-0.1`, and the consistency check's
hashes differed).

`vs_apply(epoch, batch, blobs)` on the receiver:

1. Refuses a batch from another epoch (§12.4) or while this node isn't serving
   (joining, restored): the reply says why and the sender backs off.
2. For each transaction in the batch, in order: skips it if this node's position
   for its origin is already past it (a duplicate); if it names a table or column
   this node doesn't have and the origin's schema is newer, **stops** and replies
   `paused` (§13).
3. Applies its changes in order (§9), with `vs.applying` set, and writes them to
   this node's own log under their origin (the relay copy, §7.5), advances the
   position, all in one transaction per batch.
4. Sends `NOTIFY vs_applied` (local: the receiver's replicator runs the app's
   hooks, §9.8) and returns its positions and its own latest seq.

A batch is whole transactions, up to about 1,000 changes or 1 MB.

**Large transactions** (over 10,000 changes) are sent alone, in parts of 2,000
changes, never held open across the WAN. Each part says where it starts; the
receiver records how much it holds (`admin.vs_staging`), so after a broken
connection the sender goes on from there (every reply and `vs_hello` say it), and a
part that isn't the one expected (a retry) is answered with where to resume.
Where a part starts is counted in the **origin's places** (each change carries
`k`, its place in the origin's transaction, and every node's log keeps it,
`vs_changes.k`; the origin's own log numbers them by their order), never in
the sender's own log: a sender leaves out a change whose row is gone since
(the delete that follows says it), so a relaying node's copy can hold fewer
changes than the origin's. Counted in each sender's own rows, a relaying node
taking over another's parts resumed past what the peer lacked, and those rows
never arrived, every check of convergence passing (found by the soak: 68 rows
of a 12,000-row transaction); and a copy lacking the transaction's last
changes could never end it. A part may hold fewer changes than its span; the
last one ends at the transaction's size. How a
transaction is applied depends on whether it is all-or-nothing (decided):

- **All-or-nothing (the default)**: every transaction is, unless the app says
  otherwise (an import: `Serialization#import`). Its parts are **staged** on the
  receiver (`admin.vs_staged`, local, invisible to the app). When the last part
  has arrived, the receiver applies the whole transaction in one local transaction,
  as the origin did: readers see none of it, then all of it. The long transaction
  is local, not across the network.
- **Splittable**: the app marks work whose rows don't depend on each other and
  that is one transaction only for speed (emptying a recycle bin of unrelated
  records, a bulk cleanup):

  ```ruby
  VueScaffold::Replication.splittable do
    ...   # SET LOCAL vs.splittable = on; recorded with the transaction at commit
  end
  ```

  Its parts are applied as they arrive, each committed with how far it got;
  readers on a receiver may see part of it for a few seconds.

Either way, the receiver's relay copy and position are written only when the
transaction is complete, so it is relayed whole. A transaction of up to 10,000
changes is always applied at once, whatever it's marked.

**One whose rest can never come** (as built): its origin gone (the database
lost mid-delivery, and the node rejoined under a new origin, or removed) and
no active node known to hold it (each peer's positions, from its hellos). The
replicator drops it from staging at its next poll (`Node.drop_unfinishable!`,
under the apply lock): an all-or-nothing one applied nothing, and is lost with
its origin's database like the transactions after it; a splittable one's
applied parts stay, as from a split. If a node does hold it (what was known of
its positions out of date), it relays it again whole, from its first part.
(Found by the soak test: such a leftover kept the cluster from converging.)

**Speed (measured, phase 1).** Applying a change is done by `vs_apply_change`
through functions generated per attached table (`vs_row_sync`, `vs_life`,
`vs_insert_row`, `vs_update_row`, `vs_attnums`): static statements whose plans
PostgreSQL caches, instead of planning dynamic SQL for every change (that alone
was half the time). A subtransaction per change (to catch a foreign key failing)
is only used for tables with foreign keys the parent check doesn't cover. A
100,000-row transaction of one node reaches another in about 14 s on one machine
(about 7,000 rows a second, of which about 2 s are the sender's); a 250,000-row
import, about 35 s.

Several senders apply on one receiver at once; the apply function takes row locks
before comparing versions, so concurrent applies to one row are serialized, and a
deadlock between two applies (or an apply and a local write) is retried by the
sender.

### 7.5 Relay

Every node logs what it receives, under the origin. That copy is never applied
again; it's there so the node can deliver it to someone who lacks it:

- `ie` can't reach `fsn` but both reach `hel`: `hel` sees from `ie`'s replies that
  `ie` is behind on `fsn/1` while it isn't, and after 10 s sends `ie` those
  transactions itself.
- `fsn` dies for good after `hel` got its last changes but before `ie` did:
  `hel` delivers them. Without relay copies `ie` would stay different from `hel`
  for good.

The same transaction arriving by two routes is skipped by position.

### 7.6 Pruning

A day's partition of the log (own and relayed transactions) is dropped when **both**:

- the whole day is older than `keep` (default 7 days; **at least 3 days**,
  enforced: shorter isn't practical, since a node away longer must be copied anew,
  and it keeps every join, its waits included, far inside `keep`), and
- every node in `vs_nodes` that isn't `gone` has acknowledged every transaction in it.

The minimum is for **new nodes** (§12.2): a copy of a live node's database can be
brought online as long as it's younger than `keep`, because every change made after
it is still in the logs.

Waiting for every node is for nodes that are **away**: nothing is dropped for age
while a member still lacks it, so a node away for long holds the others' logs
growing. `alert_after` warns; removing the node (§12.6) releases them.

**Never past a gap.** "Every node" is every node this node knows of: one joined
moments ago through another seed isn't known here yet, and its copy may lack
what was just pruned. So each node records how far it pruned each origin
(`vs_pruned`), and:

- a sender never sends an origin's transactions to a peer behind that horizon
  (the next it holds would skip the pruned ones): its own are refused (a
  `paused` alert: the peer is copied anew), others' left to nodes that still
  hold them (relayed, §7.5);
- each transaction sent says what the sender takes the peer to hold of its
  origin already (`after`); a peer holding less (its database replaced since
  the sender's record) answers `resume` and is sent from where it is.

## 8. Routing

- Each node is a full copy of the app and its own PostgreSQL.
- **Which node serves whom** is outside the gem: DNS or HAProxy, and it must be
  **sticky** (decided): a user stays on one node (geo DNS, or HAProxy with a
  session cookie) and moves only when that node is down. So a user always reads
  their own writes, and the gem has no routing of its own to build or maintain.
  Round robin without stickiness is not supported: a user could save on one node
  and load the next page from another before the change arrived there.
- **One primary, on demand** (`VueScaffold::Replication.on_primary { … }`): a
  block that needs one database's guarantees (a lock that keeps out every
  writer, the latest value) runs its database work on a primary the
  replicators elect, while a majority agrees on it; everything else stays
  local. A separate design: [replication-routing.md](replication-routing.md).

## 9. Applying changes: the conflict rules

Applied by one PL/pgSQL function per change inside `vs_apply`, with table metadata
cached per table.

### 9.1 Columns: last write wins

Each incoming column is written when its version is newer than the row's version
for it, and the version with it. Different columns of one row written on two nodes
both survive; the same column: the later write wins and the other value is
recorded as a conflict (§9.7).

### 9.2 Column groups

Columns that only make sense together (`starts_on` / `ends_on`, an address's
parts) are a **group**: when any of them changes, all are logged and stamped
together, and they are won or lost together (compared by the group's newest
version), so a merge never builds a combination nobody wrote. Every multi-column
`CHECK` constraint makes its columns a group by itself (so applying can't violate
one); groups that share a column are one; the app declares others in
its code (`vs_column_group :a, :b` on the model, §4), typically for its
cross-field validations.

### 9.3 jsonb merged by key

**Every jsonb column** of a replicated table is merged by its top-level keys (the
gem's own tables keep a good deal in jsonb: a user's tokens, session data, an
audit's `meta`, `__vs_data__`). An update logs the keys it set and the keys it
removed (`$merge`, `$del`), never the whole value, and each key gets its own
version (the column's versions are then an object: key → version, `*` for keys
without their own). Two nodes setting different keys both keep theirs; the same
key, the later write; a removed key stays removed against an older set.

A whole value written over the column (a change to or from something that isn't
an object: `NULL`, an array; or a row's insert) sets every key it's newer than
and removes every other key it's newer than, leaving keys written later alone;
so whole writes and key writes arriving in either order end the same (versions
included: this was found by the random convergence test). Only top-level keys
merge: a nested object is one key's value. Arrays and scalars are single values.

A column whose object must stay whole (a document whose keys only make sense
together) is declared `vs_jsonb_whole :column` on its model: then the later write
wins the whole value. A column in a group (§9.2) isn't merged by key either.

### 9.4 Inserts, deletes and a row's lives

A recycle-bin restore inserts a deleted record again under the same id, so one id
can have several **lives**: each insert starts one, identified by the insert's
version (the row's base version, §6.4). Every change carries the life it was made
in (an update's or a delete's `b`: the row's base version when it was written),
and applies only to that life. This is what keeps nodes identical when deletes,
restores and edits made on different nodes arrive in different orders (found by
the convergence tests, §17):

- **Delete wins** over concurrent updates of the same life: a delete removes the
  row if the row here is that life or an earlier one, and leaves a tombstone
  `(table, id, life, v)` in `admin.vs_tombstones` (local): the life it ended and
  the delete's version. An update for a life that was deleted is dropped.
- **A delete of an earlier life** doesn't remove a later one (a restore that
  arrived first); its tombstone is still recorded.
- **An insert** applies when no tombstone has ended this life or a later one: a
  restore (a later life) wins over the delete of an earlier one; a stale copy of an
  ended life doesn't. Two nodes restoring the same record concurrently make two
  lives; the later one wins, and a delete of the earlier doesn't touch it.
- **A later life arriving while an earlier one is still here** (the restore
  before the delete): the earlier life ends as a delete would end it, its children
  with it (§9.5), then the later one is inserted. Updating it in place would leave
  the earlier life's children attached to the new one.
- **An update for a life that isn't here yet** (no row, or an earlier life; its
  insert is coming by another route) is **held** in `admin.vs_held` and applied
  when the insert arrives. It never becomes an insert.
- **Tombstones are dropped** once every node has the delete and everything each
  node wrote before seeing it has arrived here. Until then a late update can
  still turn up and must find the tombstone; dropped too soon, a stale insert of
  the deleted life would bring the row back on one node alone.

  As built (`Node.prune_tombstones!`, with the log's prune, every 10 minutes): a
  tombstone knows the transaction it was written in (a trigger on
  `vs_tombstones`: a peer's being applied, from the batch; this node's own, its
  seq stamped at commit). It's **acknowledged** once every active node holds that
  transaction (`vs_peer_positions`), then **fenced**: each node's head as
  recorded after that (every hello records it, at least once a minute), so
  whatever a node wrote before it had the delete is at or below its fence. It's
  **dropped** once this node holds every node's changes up to its fence and it's
  older than the log's `keep`. Membership changed since its fence: fenced again.
  Tombstones from before this was built are looked up in the log once; a delete
  no longer there was pruned, which needs every node to have had it, so they
  count as acknowledged. Kept for ever, they grew about 3.3 million a day in the
  5-day soak.

### 9.5 Foreign keys

Within one origin, transactions arrive in commit order and their changes in
statement order, so parents come before their children as they did at the origin.
Across origins:

- **The parent's life.** A change that sets a foreign key also carries the life of
  the parent the writer saw (its base version, read when the change is captured).
  Where it's applied, the parent's life here decides: the same → applied; a later
  life here (the one the writer saw was deleted and restored since) → as if
  deleted, below; the parent missing, or an earlier life here → **held** until the
  life the writer saw arrives.
- **A child whose parent hasn't arrived** (no row, no tombstone): held, like an
  update.
- **A child whose parent was deleted** (tombstone): the foreign key's own `ON
  DELETE` decides, as if the child had existed before the delete: `CASCADE` → the
  child is deleted; `SET NULL` / `SET DEFAULT` → the child is kept with that
  value; `RESTRICT` / `NO ACTION` → delete wins: the child is deleted (where the
  child is already here when the parent's delete arrives, the apply deletes it
  first, then the parent, rather than failing on the constraint). Every node
  reaches the same result whichever arrived first, the node that had the child
  doing it through the database's own cascade. A deleted child goes to the recycle
  bin with the parent, so it can be restored; the conflict is recorded.
- What happens to a child because a parent's delete was applied (a cascade) isn't
  logged as a new change: every node does it itself.

### 9.6 Local columns

Values each node keeps for itself, typically counts kept by triggers (a folder's
unread count): `vs_local_columns`. The children replicate; each node's triggers
count them, so two nodes adding at once lose nothing. A column incremented with
`x = x + 1` and replicated would lose increments under last write wins; the gem
can't detect such columns, so the developer must make them local or store the
increments as rows.

### 9.7 Conflicts: recorded once, where the losing write was made

A conflict is two writes made **concurrently** (neither writer had seen the
other's) where one undoes the other. A change arriving late that the winner's
writer had already seen is no conflict: it's an ordinary later edit. To tell the
two apart, every update and delete carries `~`: the row's latest version its
writer had seen. Where a change applies over a write of **this node's** that is
newer than that, the writer hadn't seen it: a conflict, recorded here, in
`admin.vs_conflicts` (local). So each conflict is recorded exactly once, by the
node whose write lost, which is also where the person who made it is:

| Kind | What happened here |
|---|---|
| `overwritten` | this node's edit of some columns was replaced by a concurrent later one with different values (one entry per losing change, with the values that replaced it) |
| `edit_lost_to_delete` | this node's edit, then a concurrent delete from another node: the delete wins |
| `deleted_with_parent` | a row added here went with its parent, deleted concurrently elsewhere (the cascade, §9.5) |
| `unique_loser` | a record made here lost a unique value after a split (§11.2) |

**Nothing lost, no conflict.** An `overwritten` is recorded only when real
data was lost: a column whose value here differs from the one that replaced
it. Several nodes writing the same values at once (at boot each loads the
same help pages, seeds, settings) lose nothing, so none is recorded. Nor do
`updated_at` and `lock_version` count, which differ on every write, nor a
table's **quiet columns**, declared on its model (`vs_quiet_columns
:touched_at`, a counter...): differing alone, they aren't a conflict; with a
real difference, the conflict's values are the differing columns only. A
column that stamps when something happened (`closed_at`) is quiet only while
**both sides have a value** (`vs_quiet_when_set :closed_at`): two nodes
stamping the same event a moment apart lose nothing, but NULL on one side
and a value on the other is a real difference (closed on one, reopened or
never closed on the other), so it's a conflict. The apply is the same either
way (last write wins, its `updated_at` kept). Quiet columns of either kind
aren't compared by the consistency check: they change what is recorded,
never the data.

That node's replicator then writes an **audit entry** on the record (event
`conflict`, operator `replication`, when the model is audited): an ordinary write,
so it reaches every node once and the record's history explains the change
everywhere.

**A record that went** (it lost a unique value, §11.2, or went with its parent):
the same node writes a recycle-bin entry with its row, so it can be restored, and
emails whoever saved it last (the operator of its latest audit entry): what
happened and why, the validation error they couldn't get at the time. Once, from
that node. (Pushing it to their open pages as well needs a notification store the
gem doesn't have.)

### 9.8 What the app sees

Applying runs SQL, not Rails callbacks. After each `vs_apply` that applied
something, the receiver sends itself `NOTIFY vs_applied`; its replicator (the app
loaded) runs `VueScaffold::Replication::Hooks`, which reads what was applied since
it last ran (a position per origin, `admin.vs_hook_positions`; the first run starts
from then) and, per table and model:

- signals the changed records to open pages, as a local write would
  (`VueScaffold::Live`);
- calls the model's `vs_on_replicated(created:, updated:, deleted:)` (ids): what the
  app does after its own writes outside the database (a node-local feed, files on
  disk, a cache). The gem's own models have theirs: settings refresh their cache
  and open pages' client settings; groups, memberships and permissions make open
  pages reload permissions (authorization caches follow the replicated
  `authorization_cache_key` by themselves).

Hooks run at least once per node (a crash may repeat one) and must tolerate it.
They write node-local data only: a replicated write from a hook would be made once
per node, so it's refused (`VS004`, from `vs.hook`, set while hooks run). A side
effect that must happen once cluster-wide (an email, a push notification) belongs
to the node where the write was made, not here.

### 9.9 What convergence relies on

Last write wins makes every node end with the same data **only if applying is
deterministic**: the same changes give the same rows on every node. The gem makes
sure of that rather than trusting it:

- **An apply writes exactly the change.** The app's own triggers still fire while a
  change is applied (they keep local columns, §9.6), but `zz_vs_replicate`, running
  last, sets every replicated column back: those in the change to the change's
  values, the others to what they were. A trigger that stamps `updated_at =
  now()` or computes something node-specific can't make the nodes differ; its
  effect on replicated columns happens only where the write was made, and travels
  as part of the change.
- **Hooks don't write replicated data.** `vs_on_replicated` runs once per node; a
  replicated write from it would be made N times with N different clocks. The gem
  raises when a hook writes to a replicated table (capture refuses it while the
  hook runs); hooks write local data only.
- **The duplicate rule is deterministic** (§11.2): every node keeps the record
  that took the value first, from the same versions.
- **Every change reaches every node**: kept until all have it (§7.6), relayed
  (§7.5), never dropped by a pause (§13) or a failed apply (the sender retries; a
  change that fails the same way for an hour is alerted on, never skipped).

The harness's convergence tests (§17) check all of this: every table identical on
every node after random concurrent writes, partitions and heals.

## 10. Unique values: claimed across the cluster

Every unique index on a replicated table is enforced across the cluster: a value
is **checked with every live node before it's saved**, waiting up to 5 s, and is
never saved on two nodes at once except in a split (§11.2). It's enforced in the
database, so it holds for every writer and every kind of uniqueness, not only for
Rails' `validates uniqueness` (which only sees its own node and races anyway).

**Keys.** The gem reads unique indexes and constraints from the catalog,
including multi-column, expression (`lower(address)`) and partial indexes; not the
primary key. A row's key for an index is the index's own expressions evaluated on
the row, so normalization is the database's. A row outside a partial index's
`WHERE`, or with a NULL in the key (unless `NULLS NOT DISTINCT`), has none.

**Enforcement: in the capture trigger.** `zz_vs_replicate` (after the app's
BEFORE triggers) checks, for each claimed unique index whose key the write sets or
changes, that a **granted claim** for this record is in `admin.vs_claims`, else
raises `VS001` (the index and key in its detail). Applied changes aren't checked
(they were claimed where they were made). A cluster of one checks nothing (no
other active node). The keys come from generated functions (`vs_keys`,
`vs_key_owner`, `vs_key_version`, §6), used by Ruby too, so the normalization is
the index's own, defined once.

**Getting claims.**

- Rails saves (`save`, `create`, `update`): a `before_save` of every model
  (`VueScaffold::Replication::Claiming`, when replication is on) computes the
  record's keys and claims them all in **one round**, then writes; this node's own
  claim on the save's connection, so it goes with its transaction. A value that's
  taken becomes the usual validation error on the index's column (`:taken`); a
  value another record is claiming at the same moment, past the limit, a base
  error ("try again"). A save that rolls back withdraws its claims.
  The save's connection is used as Rails uses it (`with_raw_connection`,
  `Sql.active_record`), never through `raw_connection`: that marks the
  connection dirty, and Rails never reconnects a dirty one. Found by the
  soak: after a database restart, every job tick of that replicator failed
  for good ("PQsocket() can't get socket descriptor") until the process
  restarted; a puma connection that had claimed a value was the same. The
  replicator's job claims and `settled?` use it the same way.
- Each app process keeps its own connections to the peers (as `vs_peer`, one per
  peer, shared by its threads), re-read from membership every 30 s; a peer that
  can't be reached isn't retried for 10 s. (Simpler than the replicator's Unix
  socket first planned; the socket may come for other programs.)
- Writes that skip callbacks (`update_all`, `insert_all`, raw SQL) get `VS001` when
  they set a unique value: claim first (`Claiming.claim!`), or write under `SET
  LOCAL vs.unclaimed = on`, settled after the fact like a split. Each refusal
  in an app process is kept and alerted on (§15, `refused:<table>:<index>`). An
  `upsert_all` is refused even for rows already there: the insert it tries
  first is checked before the conflict turns it into an update. (Retrying such a
  statement after claiming, as first planned, isn't built.) Other programs do the
  same: call `vs_claim_grant` on each node, or write unclaimed. Refusing by default
  makes a program that doesn't know about claims fail loudly instead of making
  duplicates.
- Indexes the app writes in bulk (join rows, memberships), where a duplicate just
  merges, are opted out on the model (`vs_unique_after_the_fact :index`, §4): no
  claim, settled when changes meet.
- The tests find the writes a cluster would refuse before they ship
  (`Replication::WriteCheck.enable!` in the app's test_helper; the generator adds
  it). With replication off there, it watches each INSERT and UPDATE: one setting
  a claimed index's columns outside the record's own save (`insert_all`,
  `upsert_all`, `update_all`, `update_columns`, `Model.import`, raw SQL; a raw
  write in another record's callback too) fails its test, saying what to do.
  Passed: `SET LOCAL vs.unclaimed = on`, a table claimed in the same transaction
  (`Claiming.claim!`, `claim_records!`), a test's own fixtures
  (`WriteCheck.unchecked { }`). Found on its first run: the recycle bin's recovery
  (a bulk insert: now `claim_records!` first, as each save would) and a
  postgrid import's bulk upsert (now unclaimed on purpose). Membership's own unique origin numbers are opted out (a node registers
  through one seed; two nodes joining at once through two seeds remains the open
  case of §3.1).

**Claiming.**

1. A claim: `(index, key) → record id, node, clock`.
2. The saving process calls `vs_claim_grant` on every live node, its own included,
   the peers in parallel. Each grants it in one transaction when no row of
   its own has the value (other than this record) and it holds no other live
   claim on it; the claims table's unique index on `(index, key)` makes two claims
   arriving at once collide atomically. Otherwise it refuses and says why. A node
   still joining doesn't vote (it serves no one).
3. Every live node must grant. One that doesn't answer in 2 s counts as down for
   this claim: a down node serves no one, so it can't be saving the same value.
   (Claims for any-node jobs need a majority of all active nodes instead, §14.3:
   there, availability matters less than never running twice.)
4. Two claims for one value at the same moment, each granted by some nodes:
   both are withdrawn and retried after a short random pause. Still unsettled after
   5 s: "couldn't check this with the other sites; try again".

**How long a claim is held**: until the row arrives at that node by replication, or
the claim is withdrawn (the save failed). A claim whose node crashed before either
is checked after 60 s with `vs_record_exists` on the claiming node: no record →
dropped; node unreachable → kept (refusing a value for a while is safer than
allowing it twice). Claims are local to each voter, not replicated.

**Freed values**: a deleted or renamed value is freed on each node as the change
arrives, so another node may refuse it for about a second.

Cost: one round trip to the farthest live node (25–45 ms here) per save that sets
a unique value; a collision adds a pause; at worst 5 s.

## 11. Partitions and split brain

There's no special mode: a partition is just peers that can't be reached. Each side
keeps serving its users and logging; when the link is back, each side delivers its
backlog to the other (§7.2), and the rules of §9 merge them. Because applying is
order-independent, the result is the same as if the changes had arrived one by one.

### 11.1 What the rules settle

| Both sides... | Result |
|---|---|
| changed different columns of a row | both kept |
| changed the same column (or group) | the later write; the other recorded and audited |
| one deleted, one edited the row | delete wins; the edits recorded (the row is in the recycle bin) |
| one deleted a parent, one added a child | the foreign key's `ON DELETE` (§9.5) |
| saved the same unique value | §11.2 |
| incremented a replicated counter | one increment lost: such columns must be local (§9.6) |

### 11.2 The same unique value on both sides

Each side checked only among the nodes it could reach, so both may have saved it.
When they reconnect, the apply meets the local unique index (`vs_settle_unique`):
**the record that took the value first keeps it** (the older version of the
columns the index reads), and the other is deleted, on every node by the same
rule, so no message is needed; its later changes find its tombstone. The same
rule settles indexes opted out of claims and writes made unclaimed.

The node where the losing record was made records the conflict with the record's
row (§9.7); its replicator then writes a recycle-bin entry with that row (so it
can be restored, under another value), the conflict to its audit trail, and an
email to whoever saved it last (`VueScaffold::ReplicationMailer`; the gem has no
notification store). Its children deleted with it are recorded the same way
(`deleted_with_parent`).

An app could do better where the loser carries data (a hook to merge the loser
into the winner, run deterministically on every node): not built; the recycle
bin keeps the loser for someone to merge by hand.

### 11.3 What to watch for

- **Jobs that push data out** (to an outside API) during a split may carry a value
  that later loses. Rule: such a job reads the row when it runs, never a value
  captured when it was queued. Jobs waiting for their owner node
  (§14) run after the heal and read the merged data.
- **The same action on both sides** (an invitation sent twice): each side's actions
  are its own. Accepted.
- **Side effects of ordinary work** done during a split (a user's email sent, a
  notification) are the node doing its job: accepted (decided).
- **Irreversible business actions** are the one real risk: a sign-up that sends a
  coupon, a prize or a payment, and a record later moved to the recycle bin as a
  unique loser; the coupon can't be taken back. Rare, and the app's to handle; the
  gem gives it a check to run first:

  ```ruby
  VueScaffold::Replication.settled?(record)
  # true when this node reaches every active node, nothing is pending either way
  # between them (every conflict a split could cause has been resolved), and the
  # record still exists. Always true in a cluster of one.

  class SendWelcomeCoupon < ApplicationJob
    vs_wait_settled :user   # re-queued (every 30 s) until settled?(user); then run
  end
  ```

  Outside a split this costs nothing: the record's transaction is acknowledged
  within a round trip, so the job runs at once. During a split the action waits
  until the sides have merged, and doesn't run at all if the record lost. The
  gem's guide says which actions need it: anything that gives away value or can't
  be undone.
- **Every side keeps serving** (decided): a node cut off from the others, even
  alone, goes on taking reads and writes as before and merges when it reconnects.
  There is no read-only mode for a minority: it would make a node that is the only
  one left (which can't tell that from being cut off) refuse every write.
- **Revocations** (a disabled user, a changed password, a removed permission) made
  on one side reach the other when the sides reconnect. That is the same delay as
  between a commit and its delivery, only longer; not treated as a problem.
- **Rules across rows** other than unique indexes ("one default address per customer", "at
  least one owner") aren't checked across the sides during a split, the same as
  uniqueness: accepted (decided). Splits between sites last minutes or hours; an
  offline node serves no one, so only a split can cause them. Where the data
  allows, model them so last write wins keeps them ("one default" as a column on
  the parent, not a flag on each row); otherwise the app can check them when a split
  heals (a job run by the node where the record was made, so it happens once) and
  tell the person, as §9.7 does for unique values.
- **Clocks**: during a long split, a node with a fast clock wins every conflict;
  the skew guard and NTP alerts are the defence. "Later" means the later clock,
  not the more deliberate edit.
- **Catch-up load**: after hours apart, both directions apply large backlogs while
  users keep working: retried deadlocks, briefly mixed state. To be load-tested.
- **Length**: there's no limit. Logs and tombstones are kept until every node has
  them and what came before them (§7.6, §9.4), so a split never ends in a
  snapshot that would discard one side's work.

## 12. Node lifecycle

### 12.1 Turning it on

Adding the configuration and deploying on one node: the gem creates the epoch
(§12.4), the node's origin `fsn/1`, adds `__vs_sync__` (empty: older than any
write), the triggers and the log. A cluster of one; nothing changes for users.

### 12.2 A new node

With Capistrano, a deploy does all of this (below: *A deploy adds the node*).
By hand, copying the database is the operator's job, with the usual tools;
the gem only turns the copy into a node.

1. Set up the server (§3.2) and add its `[Peer]` on the others.
2. **Copy a live node's database** onto it: `pg_dump` / `pg_restore`, or a
   physical copy (`pg_basebackup`). Any consistent copy will do; both of these are.
   **It must be younger than `keep` when it's brought online** (step 4): if copying
   a large database across sites takes a long time, raise `keep` on the nodes
   *before* taking the copy (and lower it afterwards). The copy holds the source
   node's local job queue too (its backend's tables, §14). That queue is the
   source's to run, and here a waiting mail would go out twice. `join` and
   `rejoin` empty it (`Jobs.clear_backend!`: skiplock, Solid Queue, GoodJob),
   and say how many jobs it held. A `pg_dump` can also leave the queue's
   rows out (`--exclude-table-data`).
   **The copy needs the data as it stands, not the history.** A `pg_dump` leaves
   out the rows of the change log and the source node's own records
   (`VueScaffold::Replication.copy_skip_data`: `admin.vs_changes`,
   `vs_conflicts`, `vs_checks`, `vs_clock_log`, `vs_clock_events`, `vs_alerts`,
   `vs_refusals`, `vs_peer_status`; a deploy's copies do, §12.2 below). It keeps
   what convergence needs: positions, the log's transaction list (small: one
   row per transaction, read by `join` and then cleared), tombstones, claims,
   and changes received but not yet applied. With `keep` at its days, the log's
   rows are most of a busy database: the 5-day soak's copies had reached 1 GB
   compressed (11.6 GB a node, nothing yet pruned at 67 h of a 3-day `keep`),
   and a rebuild under load no longer fit its round.
3. Deploy the app with `node`, `address`, `password`, `seeds`; migrations run. The
   node starts **not writable** (`VS503`): the copy still says it's the node it
   came from.
4. `bin/rails vue_scaffold:replication:join` turns the copy into this node:
   - checks the copy's age against `keep` (from the latest commit time in its log),
     on every attempt while it waits and with room for its confirmation: what the
     copy lacks must still be in the logs until every node knows the new one (found
     by the soak test: a copy aged past `keep` while its join waited); too old →
     refused, saying by how much;
   - clears what belonged to the source node (its claims, its record of peer
     positions, its clock log, its conflicts, checks, alerts) and takes a new origin;
   - clears the copy's history, whether the copy brought the log's rows (a
     whole copy, `pg_basebackup`) or only its transaction list: the log emptied,
     and marked pruned up to where the copy stands (`vs_pruned`, §7.6), so the
     new node never relays a change from before the copy. Whoever still lacks
     one gets it from a node that logged it (§7.5); the app's hooks start from
     the copy (§9.8);
   - sets this node's positions from the copy: for the source's own origin, the
     source's last transaction in the copy; for every other origin, the source's
     positions in the copy. They're consistent with the data because the copy is;
   - records the system identifier and timeline (§12.3) and registers with the
     seed (`vs_register`).
5. Peers say hello, see its positions and deliver **only the changes made after the
   copy**, from their logs. Nothing older is applied; it's already in the copy.
   Caught up (lag under a threshold): writable, health ready.

**Joins are one at a time by agreement.** The seed gives out an origin above
every one it knows of in any way (its membership, its own, its positions, the
transactions it holds). That alone can't stop two joins at once through two
seeds from being given one origin, nor a registration from being lost with a
seed replaced right after it (both found by the soak test, when the soak's own
wait for agreement failed). So `join` itself, reaching every node over the mesh
as `vs_peer` (`vs_membership()`):

1. **Before registering**: every active node (but the one being replaced) must
   answer, and all must hold the same membership as the seed; otherwise
   refused, nothing registered ("not the same on every node yet": a join or
   removal still on its way; "can't be reached": wait for it, or `remove` a
   node gone for good). **Joining needs every active node up.**
2. **After registering**: it waits (up to 5 minutes) until every node holds its
   registration. A node out of reach meanwhile, the seed too, is asked again.
   The origin is unique in `vs_nodes`, so two registrations of one origin are
   settled first-wins as any unique value is (§11.2): the later one is deleted
   everywhere, and the join whose registration is gone from its seed is
   refused. Not confirmed in time: the registration is withdrawn
   (`vs_unregister`), refused.

While nodes are restarting, or a previous join is still spreading, `join`
keeps trying (every 10 s, saying what it waits for) up to `WAIT` (default 15
minutes). Only then is the copy made the node; a refused join leaves it as it
was, and joining again later is safe (a join marks earlier registrations of its name
gone). Should two nodes still end with one origin (a node restored from
before the check), they stop at their first contact (`vs_hello` answers
`origin_conflict`): each is copied from a live node and rejoins.

**A deploy adds the node** (Capistrano, `require "vue_scaffold/capistrano"`).
Add the server to `config/deploy/<stage>.rb` (`vs_node:`, `mesh:`) and run
`cap <stage> deploy`. Before migrating (`replication:nodes:prepare`, hooked
before `deploy:migrate`; after `deploy:updated` in an app without
migrations), every node of the stage is looked at, `HOSTS` or not, and each
database found to be one of:

| Found | What it is |
|---|---|
| empty | no database yet, or one with no tables |
| plain | the app's tables, no replication (a server from before it) |
| node | replication on, this node's |
| copy | a copy of another node, its join still to come |

What the deploy does with them:

| The stage | The deploy |
|---|---|
| no node yet, all empty | the first server listed (`FIRST=<node>` for another) is migrated, seeded and made the first node (`init`); the others become copies of it |
| no node yet, one plain | that one becomes the first node, its data kept |
| a node already | each empty server becomes a copy of a live node |
| anything else | stops before changing anything: a server out of reach (a live node down looks like none: two clusters), a plain server beside a node, two plain servers |

A copy is dumped on a live node and fetched by the new one over the mesh
(`pg_dump` over ssh with the deploy's forwarded agent, so no key is left on a
server; the live node's host key read first over Capistrano's own
connection), restored in three sections so no trigger refuses a partition's
rows, and migrated with the release. The job queue's rows are left behind
(the source's to run). Its services may start with the release: until it
joins, its database refuses every replicated write (`VS503`). Joins come
after `deploy:finished`, once the replicators run again (a join's
registration reaches the others through them), one at a time; each node's
replicator starts after its join, then the app's job workers are restarted,
whatever its backend (`set :vs_job_services, %w[myapp-jobs]`, their systemd
units; none by default): each makes again what it makes when it starts (its
schedules, its processes' rows) in the database as joined, the copy having
left their data out and a worker started before having maybe failed to
write. Then `vue_scaffold:jobs:schedules` checks skiplock's CRON schedules
(made when it starts, a failure only in its log: missing ones are scheduled,
else the deploy stops saying so; nothing to do for another backend; defined
in both modes, found missing deploying an app with the replication alone).
Recurring work on replicated data is best `vs_cron` (§14.4), the same for
every backend. The nodes joined are `fetch(:vs_joined_nodes)`
(their `vs_node` names): an app's first writes on a new node (its own
records there) hook in after the join, `after 'replication:nodes:join',
'app:first_writes'`. `:mesh_port` is the stage's, every node's: on a server
line it stops the deploy rather than be ignored. A node's `replication.yml`, when it has no
section for the stage, is written from the stage file (node, address, the
others as seeds, `keep`, `:vs_replication_settings`); a copy's also takes
the settings of the node it's copied from that the stage file doesn't set
(its `alerts:`, say), line for line from that node's own file, never its
`node`, `address` or `seeds`. One that has a section is left as it is: a
`vs_node` renamed after that names nothing on the server (edit its file, or
start it afresh).

Settings: `:vs_schema` (`admin`), `:vs_database_config`
(`shared/config/database.yml`), `:vs_copy_skip_data` (the job queues'
tables), `:vs_restore_jobs` (4), `:vs_seed_tasks` (`db:seed`, the first
node's), `:vs_seeded_marker` (a file the app's own seeding looks for,
written on the first node and the copies), `:vs_replication_keep` (`7d`),
`:vs_replication_password` (ERB, from the credentials),
`:vs_replication_settings` (a Hash, or a lambda given the first node's
name), `:vs_nodes_around_deploy` (`true`; `false`: a deploy leaves the
nodes alone, the tasks run by hand).

### 12.3 A lost database, and restores

Until it's joined, a copy restored at a node's address is nobody: it says it's
the node it was copied from, but it isn't the database that node was made in
(system identifier, timeline, database OID), so peers saying hello there are
told `copy` and deliver nothing, `vs_apply` refuses, and the app can't write
(VS503).

A node whose database is lost gets a **new copy of a live node**, as in §12.2,
then `bin/rails vue_scaffold:replication:rejoin` (the same as `join`, keeping the node's name
with a new origin, `ie/2`). Changes that only it had and never sent are gone with
its disk; the command says so.

Restoring it from its own backup instead would be dangerous: its counter goes back,
say to 500, while the others hold its changes up to 800; its next writes would be
numbered 501–800 again and skipped by everyone as already seen: silently lost.
So a restored database is detected and **stopped from writing**:

- **By itself**: `admin.vs_state` records PostgreSQL's system identifier and
  timeline (`pg_control_system()`, `pg_control_checkpoint()`). A dump restored into
  another cluster has a different system identifier; a point-in-time restore has a
  new timeline. On a mismatch the node is not writable (`VS503`) and says why. This
  works with no peer reachable.
- **By its peers**: `vs_hello` carries the caller's latest transaction. A peer
  holding more of the caller's origin than that answers `restored`, and the caller
  stops itself, but only once its latest transaction, read again after the
  answer, is still behind the peer. The head it sent may simply have gone stale:
  while the hello waited on a slow link, the node committed more and another
  node relayed it to the peer. The soak test found a node stopped for nothing
  this way. If so, the hello is asked again. A peer reporting less of this node's origin than it acknowledged
  before is refused (`peer_restored`): nothing more is delivered to it. (So each
  origin's latest transaction is never pruned: it's how far the origin got.)
- **At boot**: the app checks its identity before serving, and the replicator
  every 30 s.

A legitimate move of an intact database (dumped and restored to a new server with
the app stopped, or a major PostgreSQL upgrade, which may change the identifier)
trips the same check; `bin/rails vue_scaffold:replication:confirm` accepts it after the
operator confirms nothing was lost. When in doubt, copy a live node and `rejoin`.


**The identity includes the database's own OID** (found while writing the
soak test's lifecycle scenarios): a dump restored in place on the same server
(DROP DATABASE, then pg_restore) keeps the system identifier and timeline, so
only the peers would notice, at their next contact; a write before then reused
the node's transaction numbers, and a peer lagging behind the backup took them
while one ahead had the originals: apart for good. A re-created database has a
new OID: its first replicated write is refused (`vs_tx`), and the identity
check stops the node. A database moved intact on purpose: `confirm`, as for a
move to another server.

### 12.4 Every node lost: restart from a backup

Only when no live node is left:

1. Restore the backup on one node and run `bin/rails vue_scaffold:replication:reset`: a new
   **epoch** (a random id), a new origin, empty log, positions and claims, and only
   this node in `vs_nodes`.
2. The other nodes are copied from it and `rejoin` (§12.3).

Every call between nodes carries the epoch; a node of an older epoch (one that was
only offline, not lost) is refused both ways until it rejoins, so it can't push
changes from before the restore into the restored cluster.

### 12.5 A node that was away

Nothing special: its peers deliver what it missed, it delivers what it wrote, and
§9 merges. However long it was away.

### 12.6 Removing a node

`bin/rails vue_scaffold:replication:remove NAME=<node>`, on any other node, marks it
`gone` (the change replicates): it stops holding back pruning, claims no longer
ask it (§10: with an active node unreachable, every claim fails), and calls from
its origin are refused. Its name can be used again later with a new origin
(`rejoin`). If it still holds unsent changes and is reachable,
`remove DRAIN=1` first waits for its log to be delivered (`Node.drain!`: its
head, by its own `vs_hello`, held by every other active node, each asked the
same way; up to `WAIT` seconds, 900, then refused, saying who lacks what).
Writes on it are stopped first (traffic routed away): what it commits during
or after the drain isn't waited for. The soak test (§17) adds a fourth node
and removes it this way.

What `remove` leaves to the operator, for a node gone for good:

- **The stage file**: its `server` line deleted. A deploy looks at every node of
  the stage first and stops, changing nothing, while one is out of reach (a
  live node down looks like none).
- **The mesh**: `cap <stage> replication:mesh` then rewrites each survivor's
  `wg0.conf` from the stage file and applies it live (`wg syncconf`): the gone
  node is no longer a peer, and the preshared key each shared with it is deleted. No task of its own: the mesh is whatever the stage
  lists. PostgreSQL's peers' line and the ufw rule cover the whole mesh
  network and stay.
- **replication.yml** on each survivor (the deploy writes it only when it has no
  section for the stage): its address out of `seeds` (`join` and `rejoin` ask
  the first), and `jobs: owner:` moved to a survivor if it named the gone node.
  Owner jobs already waiting for it keep waiting: their rows' `owner` is set
  to the new one (`UPDATE admin.vs_jobs SET owner = ... WHERE state = 'pending'
  AND owner = ...`, on one node).
- **Traffic**: its load balancer pool entry (and the app's own: an email app's
  MX record and SPF address, say).

### 12.7 Rebuilding a node's server

A node whose server is reinstalled (a new OS release, a new disk) keeps its
name: it is removed while its server is rebuilt, then made a copy of a live
node again by a deploy and joined under the same name with a new origin. The
steps are a removal (§12.6) and a new node (§12.2):

1. **Its traffic elsewhere.** Nothing may write on its database while it drains;
   its database and replicator keep running for the drain:

   | On the node | During the drain | Why |
   |---|---|---|
   | its load balancer / DNS entry, then the web server (nginx) | off (traffic moved to the other nodes first) | users' writes |
   | the app server (Puma) | off | the app; with skiplock in async mode, its jobs too |
   | the job queue's own service (skiplock standalone, ...) | off | jobs write, the scheduled ones too |
   | the app's other services (an email app's daemons, say) | off | they write as well (a mail server keeps the mail queued meanwhile) |
   | PostgreSQL | **on** | the drain asks it how far the node got |
   | the replicator (`vs-replicate-<stage>`) | **on** | it hands over the node's last changes |

2. **Removed, drained**, on another node:
   `bin/rails vue_scaffold:replication:remove NAME=<node> DRAIN=1`. It returns once
   every other node holds everything the node wrote (else it's refused, saying
   who lacks what, and nothing is removed). Without the removal, the node down
   while its server is rebuilt would still count: every claim fails (§10: an
   active node out of reach), it holds back pruning, and what it hadn't sent is
   lost with its disk. With two nodes left, the `even_members` alert is expected
   until it's back. Owner jobs (`jobs: owner:` naming it) wait meanwhile.
3. **The server rebuilt**: the deploy user and its sudo rule, PostgreSQL; no
   database (the deploy makes it). Its SSH host key is new: accepted again on
   the machine deploying. Its `server` line in the stage file stays as it was
   (`vs_node:`, `mesh:`).
4. **Deployed**, every node (no `HOSTS`/`ROLES`): its empty database makes it
   a copy (§12.2). The mesh is set up again on every node first (the node's
   new WireGuard key reaches the others' `wg0.conf`, applied live), the copy is
   made from a live node over the mesh, and after `deploy:finished` it joins
   under its name with a new origin (a join marks earlier registrations of its
   name gone), its CRON schedules checked (`vue_scaffold:jobs:schedules`).
5. **Its traffic back**: its load balancer / DNS entry, once `bin/rails
   vue_scaffold:replication:status` shows it caught up.

No deploy between 2 and 4: a deploy looks at every node of the stage first
and stops while one is out of reach, and a removed node still running would
be taken for a live one.

## 13. Schema changes and rolling deploys

- A change naming a table or column the receiver doesn't have (attached:
  known to replication there, not only in its catalog) **pauses** that
  delivery (`vs_apply` replies `paused`; the sender retries every 30 s and on
  reconnect) until the two nodes' migrations agree. As built there's no schema
  version: a name unknown here pauses whichever side is newer. A column added
  on the sender: until the receiver adds it. A column the receiver dropped,
  still written by a node not migrated: until that node drops it too.
- **Dropped columns and tables** (as built, found probing schema changes): a
  change in a node's log can name a column or table dropped since (every
  insert names every column, so a node's insert before its own migration
  does, as does any change a node away during the drop hasn't had yet). The
  sender leaves out values of columns it no longer has, and changes of tables
  it no longer has (still counted in their transaction); before, such a change
  stopped that sender for good, every later change behind it. A receiver that
  still has the column fills it from its default (so a NOT NULL column without
  one needs a default, or to be nullable, before it's dropped: the two-step
  deploy's first step). A change for a table this node dropped first pauses,
  as a column does. The sender reads its column names again whenever a change
  names a number it doesn't know and after a pause. Each row's version for a
  dropped column goes with it, on each node as its migration runs (as a
  rename's moves, triggers off): a node that applied a write to the column
  before its own drop kept the version, one that got the write after (left
  out) never had it, and the rows differed for good (found by the check soak).
- **Renamed columns** (as built): attach keeps each table's column names by
  number (`vs_tables.attnames`); a number under a new name since is a rename.
  Each row's versions (`__vs_sync__`, keyed by name) move to the new name, on
  each node as its migration runs, with the app's and the gem's triggers off
  for that update (nothing of the app runs, nothing is logged): left under the
  old name, the column's history was lost and an older write could win (two
  nodes apart for good, in the probe). The old name is kept
  (`vs_tables.renamed`, old => new; renamed twice, the oldest to the newest):
  a change still naming it (a node not migrated yet, a sender started before
  the rename) is applied as the new, including a large value's type. A new
  column taking an old name ends that rename. A rename in the same deploy as
  the gem release that brought this isn't seen (no names kept before it).
  The names and types by number (`attnames`, `atttypes`) are this
  database's: a copy restored elsewhere numbers a table's columns anew (its
  dropped ones left out), so a copy's are renumbered by name first
  (`vs_tables.atts_db` says which database they were taken in), before
  attach or a migration compares anything with them. Found by the soak: a
  node copied after a column was dropped took every later column for
  renamed, and moved each row's versions to the wrong one. The functions
  generated with column numbers in them (each table's capture functions,
  `vs_attnums`) are made anew with it, at the join: a copy's are the
  source's. Found by the soak: a node joined from a copy logged its writes,
  and those it received, by the source's numbers until a migration
  attached again; it sent them on as other columns, and a text value sent
  as a bigint paused every peer.
- **Renamed tables** (as built): attach marks each replicated table with a
  comment on its `__vs_sync__` column naming its `vs_tables` number (the gem's
  own column: the app never touches it; the comment goes with the table
  through `RENAME` and `SET SCHEMA`, and through pg_dump to a node copied from
  another). Before any table is registered by name, the one table carrying a
  number's mark, where that number's name is gone or is another table now,
  takes the number under its new name: its log and tombstones (by number)
  follow, and its changes are sent under the new name. The old name is kept
  (`vs_tables.old_names`): a change, a waiting change or a claim still naming
  it (a node not migrated yet) is this table's, unless a table has that name
  again. A copy made with `LIKE ... INCLUDING ALL` (the comment with it) is a
  new table: the named one is still there. Unique indexes renamed (as
  `rename_table` renames them, or `rename_index`) are found by what they
  index (expressions, condition, NULL rule) and their old names kept for
  claims (`vs_tables.renamed_indexes`): a claim from a node not migrated, by
  the old names, still finds a value taken. An event trigger would see renames
  as they happen, but needs a superuser; table OIDs change with a dump and
  can be reused, so a mark it is. Not seen: a rename in the deploy that brings
  the marks, and a table dropped and created again (a new table).
- **A dropped table's row** (`vs_tables`) is forgotten once nothing here names
  its number (`Node.prune_tables!`): its tombstones and held changes at once (no
  row of it can come back: a change for a table this node lacks pauses until
  its sender drops it too, then is left out; an update held for its row, whose
  insert a sender that dropped the table first left out, waited for good: found
  by the schema-change soak, a node that never converged), the row once the log no longer holds its changes
  (after the keep), with its trigger functions. Its number is never given again
  (`vs_state.last_table_num`). Peers name tables, not numbers, so a peer still
  holding its row is no matter (suggested by the vpn app: three dropped tables'
  rows left behind).
- **Column type changes** (as built, found probing type changes: a value
  logged before the sender's own migration, text where the column is an
  integer now, failed every delivery of it for good, even once every node had
  migrated; the doc said it went on). Attach keeps each table's column types
  by number (`vs_tables.atttypes`); a number with another type since is a
  type change. Each change logged before it (this node's and those relayed)
  loses that column's value from the log, so the sender reads it from the row
  as it does a large value: the value as this node's migration made it (its
  `USING`), when that change last wrote the column, or nothing, when a later
  write carries its own. A change held here, with no row to read, keeps a value
  the new type takes and loses one it can't. Meanwhile, nodes apart: a value
  a column here can't take **pauses** that delivery (`a value of another type:
  table.column: ...`, nothing applied; an all-or-nothing transaction's staged
  parts taken again from its start) until the two nodes' migrations agree,
  then goes on; a change about to be held is checked first (a held value its
  column can't take would fail every later delivery). Only such a value
  pauses: any other error stays one. A value the new type does take, from a
  node not migrated, applies as PostgreSQL casts it, not as the migration's
  `USING` would: a `USING` that changes values, not only their type, needs
  the two-step deploy (a new column, filled, then the old one dropped). A
  type change in the deploy that brings this isn't seen (no types kept
  before it).
- **Each migration attaches the tables it changed, in its own transaction**
  (`Replication::Migrating`, prepended to `ActiveRecord::Migration` when
  replication is on; `Replication.migrating` for a change made otherwise): the
  tables whose columns, names or types it changed, and new ones, compared with
  the catalog before it. Found by the soak's rolling deploys: attached only
  after `db:migrate`, a column renamed or dropped refused every write to its
  table until then (the capture trigger names each column; the app's other
  writes too, not only those of the column), and a column added wasn't
  captured. Only those tables: the migration holds their locks already, and
  attaching every table would hold each one locked (its trigger dropped and
  made again) until the migration commits. A migration without a transaction
  (`disable_ddl_transaction!`) attaches them right after its change. A
  migration holds deliveries (the apply lock, `vs_apply`'s) until it commits:
  found by the check soak, a delivery that read the column names just before
  a rename, then waited for the table, wrote by the old names after (the
  value lost, its version under the old name: two nodes apart for good). A
  long migration holds deliveries up; they time out and are tried again.
- After migrations and at boot the gem attaches the triggers and `__vs_sync__` to
  new replicated tables, regenerates claim triggers when unique indexes changed and
  column groups when `CHECK` constraints changed.
- Migrations run with capture off: each node's migration does its own rewrite.
  Data fixes meant to replicate go in a job or a rake task.
- A destructive migration (dropping a column) still follows the two-step deploy:
  the app stops using the column (and it gets a default or becomes nullable),
  then it's dropped. The sender leaves out values of a dropped column; the
  first step keeps the app working on nodes not migrated yet.
- **All nodes run the same app and gem version**; a deploy rolls through them in
  minutes. The status page warns when versions differ for longer.
- **The log format and `vs_apply` stay backward compatible** across gem releases:
  a node may hold up to `keep` days (or more, for a node that was away) of changes
  written by an older release, and must still send and apply them. A release that
  changes the format reads the old one, and the old reader is only dropped once no
  log anywhere can hold it (a release note says when).

## 14. Background jobs

The app's job backend (skiplock, Solid Queue, GoodJob or another
ActiveJob adapter elsewhere) is used **as it is**, and stays **entirely local**:
its tables are never replicated, each node's workers run the jobs in its own
tables. The gem adds replicated jobs **above** ActiveJob, so it needs no change in
any backend and works with whichever the app uses.

### 14.1 Three kinds

| Kind | Declared | Runs | If a node is down |
|---|---|---|---|
| **Local** (default) | nothing: any ordinary job | on the node that queued it, once | its jobs wait for it |
| **Owner** | `vs_replicated owner: :fsn` | on the named node, once | they wait for the owner |
| **Any node** | `vs_replicated :any` | on one node, whichever claims it, once | another node runs it |

```ruby
class CrmSyncJob < ApplicationJob
  vs_replicated owner: :fsn         # the owner can also come from the YAML (jobs: { owner: fsn })
end

class RebuildSearchIndexJob < ApplicationJob
  vs_replicated :any
  vs_cron "*/15 * * * *"            # once per slot for the whole cluster (§14.4)
end
```

Which jobs are which (sending email from every node or from one, say) is the app's choice. Jobs that push
data out read the rows they act on when they run (§11.3); jobs with irreversible
business effects also wait with `vs_wait_settled` (§11.3).

### 14.2 How a replicated job runs

1. **Queued.** `perform_later` on a replicated job class goes to the gem's adapter
   (set on the class by `vs_replicated`), which writes a row to **`admin.vs_jobs`**
   (replicated): the job's id, class, serialized arguments, `scheduled_at`, kind,
   owner, state `pending`. It reaches every node like any change.
2. **Dispatched.** The replicator (§7.1), woken by the row's NOTIFY, looks at due
   `pending` jobs it may run:
   - an owner job, only on its owner node;
   - an any-node job, on any node, after a **claim** (§14.3);
   - none while the node is catching up (health `catching_up`, §15): its rows
     of the jobs are stale, and so is the data a job would work on. Past
     `CATCH_UP_MOST` it serves again, and dispatches again.
3. **Handed to the local backend.** In one local transaction the replicator marks the
   row `running` on this node (replicated, so the others know) and enqueues a local
   job, `VueScaffold::Replication::RunJob(vs_job_id)`, through the app's ordinary
   adapter (with skiplock: a row in `skiplock.jobs`, default namespace). One
   transaction: either both happen or neither. (A backend in another database,
   such as Solid Queue's own, can't share it; then the row is marked first and the
   local job id recorded, and a `running` row with no local job is re-enqueued at
   start-up.)
4. **Run.** The backend runs `RunJob` like any job; it performs the real job from
   the stored data (`ActiveJob::Base.execute`).
5. **Done.** `RunJob` marks the row `done` (replicated). The claim's grants are
   released as that change reaches the voters. Rows are pruned after `keep`.

Retries and crashes use the backend's own mechanisms, unchanged:

- **The real job's `retry_on`** re-enqueues it: that goes through the gem's adapter
  again, so the row is `pending` again and any node (or the owner) takes the retry.
- **An exception not handled by the job** makes `RunJob` fail, and the backend
  retries it on the same node, as it does for any job (skiplock: with backoff, up to
  its limit; when it gives up, the gem marks the row `failed` and alerts).
- **The node crashes mid-job**: the local job row is still in its backend; when the
  node restarts, the backend resets and reruns it (skiplock's start-up `flush`), as
  on a single server. Meanwhile the row is `running` on that node and its claim is
  held, so no other node starts it.
- **The node's database is lost**: its backend's queue went with it. Rejoining
  under its name puts the jobs `running` on it back to `pending` (`join!`). Its
  new database is a copy of another node's, that node's queue included, so
  `RunJob` runs a job only when the row says it's running on this node.
- **A worker gone without its host** (the node's machine rebuilt or renamed,
  its database kept): skiplock frees a dead worker's jobs only on its own
  host by default (host-affine), so the old hostname's would be held for
  good. A node's queue is only its own, so set skiplock's `stale_worker`
  (seconds without a heartbeat, any host; in skiplock's next release) on every node.

### 14.3 Any-node jobs: the claim

A claim on the job's id (`vs_jobs:<id>`, §10's claims) that needs grants from a
**majority of the cluster's active nodes**, not from every reachable one:

- only one side of a split can hold a majority, so a job never runs on both sides;
- with one node of three down, the other two are a majority and keep running jobs;
- two nodes claiming one job at the same moment collide on the voters' unique index
  (§10); one wins;
- a voter whose row of the job is `running` or `done` (any state but `pending`)
  refuses (`taken`). The claim is released when the job ends, so without this a
  node behind, its row still `pending`, could claim the job again and run it
  twice; now the nodes that know it ran refuse, and it can't get a majority.
  (The dispatch's gap, found later, whatever the backend: the backend only runs
  what it's handed);
- **when a claim is released**: the node that ran the job withdraws only its own
  claim. Every other voter keeps its grant until the job's end (`done`, `failed`,
  `skipped`) arrives there by replication (`vs_apply` drops it; from then on the
  voter refuses as above). Not on `pending`: another node's insert of the same
  cron slot arrives as `pending` while a claim on it holds. Released everywhere
  at once, as first built, a voter whose row was still `pending` (the job's
  `running` and `done` not there yet) granted a second node's claim: the soak
  saw a cron slot run on two nodes 70 ms apart (2026-12-28);
- **a claim withdrawn is the withdrawer's own**: a job's claims all name the job,
  so a withdraw by record (a node whose claim lost, taking it back) removed the
  winner's grant too, and a third node's claim then went through
  (`vs_claim_release` deletes only the calling node's);
- **a stale claim** (older than a minute, the job not ended here) is dropped only
  when its claimant says it never started the job (its row `pending`, or none:
  it crashed between claiming and starting), and kept while the claimant can't
  be asked; a removed claimant's are dropped. Dropped because the row here
  wasn't `running`, a voter still behind let a second node claim it;
- a lone node runs no any-node jobs until it rejoins a majority; with **two** nodes,
  the majority is both, so one down and these jobs wait (as owner jobs do);
- removing a crashed node (`vue_scaffold:replication:remove`) releases its grants and its
  `running` jobs go back to `pending`; another node runs them, possibly partly twice,
  which is the price of removing a node mid-job. As built: each replicator's turn
  (`Jobs.release_gone!`) puts back the jobs running on a name whose every
  membership row is gone. A name not known yet, its membership still on its way,
  is left alone. This wasn't built at first: postgrid found a job left `running`
  on a removed node.

`vs_wait_settled` isn't used for this: "settled" needs every node reachable (one node
down would stop every any-node job) and every node would see the job settled and run
it. The majority claim alone gives exactly once and survives a node down.

### 14.4 Cron for replicated jobs

The backend's cron (skiplock's `CRON` constant) is local: on a cluster every node
would run every cron job. That's right for local work (cleaning a node's own tables)
and is left as it is. For a job that should run once per slot for the whole cluster,
`vs_cron` on a replicated job class:

- every node's replicator, at each slot, inserts the job's row with an id derived
  from the class and the slot (UUIDv5) and the slot's time as its version (origin
  0: the same on every node; an insert takes a given version under `SET LOCAL
  vs.version`), and the same data (its `enqueued_at` the slot's: ActiveJob's
  `serialize` stamps the moment it runs, `Jobs.cron_data`). The nodes' rows are
  the same row of the same life, so they merge into one; later changes
  (`running`, `done`) have later versions and win over any late copy. Equal
  versions are never told apart, so anything in the data that differed would
  stay each node's own: postgrid's nodes each kept their own `enqueued_at` on
  every slot, and the daily check reported the rows as inconsistent. A peer's
  copy can arrive while this node's own insert is not yet committed: it finds
  no row, its insert waits, then meets the primary key. A row's change that
  meets its own primary key (the row inserted meanwhile) is applied again, to
  that row (found in production: the whole delivery refused and sent again, a
  few times an hour on every node);
- the row is then dispatched like any replicated job: once, on the owner or the
  claim's winner;
- a node only inserts the current slot (a node that was down doesn't make up missed
  slots; the others ran them). Slots still pending behind a later slot of their
  class are skipped when jobs are dispatched (state `skipped`), so only the latest
  runs. Without this, an owner job's slots pile up while its owner is away and
  then all run one by one; postgrid once had 568. A slot older than `keep` is
  skipped too, even the latest: the other nodes ran it long since and may have
  pruned their row of it (each prunes its finished jobs after `keep`), so no
  voter would refuse a claim (found by the soak with a short keep: a node back
  from longer away ran a slot twice);
- an owner job's slot names the class's owner, else `jobs.owner` from
  replication.yml (as a job queued the usual way). With neither, the slot isn't
  scheduled and an error is logged: each node would name itself;
- the expression is the usual five fields (minute hour day month weekday: `*`,
  numbers, ranges, lists, `/step`), read by the gem itself (no cron library).

`vs_cluster_cron` is for a job that runs with or without replication: with it,
`vs_cron` (and `vs_replicated :any` unless the class declares otherwise); without,
the backend's own cron (`CRON`, set on the class) and an ordinary job. Replication
is looked at when the class loads (`CRON`, which skiplock reads as it starts) and
at each tick (the slot). The gem's `VueScaffold::SessionsCleanupJob` uses it: its
deletes are of replicated rows, and with skiplock's cron on every node at once,
one node's deletes reached another while its own ran, and the two deadlocked
(postgrid, 2026-12-28). Work on a node's own data (`AttachmentCacheCleanupJob`,
the download cache on its disk) keeps the backend's cron.

### 14.4a As built (phase 5)

- `vs_replicated owner: :node` / `vs_replicated :any` sets the class's queue
  adapter to the gem's (`Replication::Jobs::Adapter`), which writes the job to
  `admin.vs_jobs` (the serialized job one jsonb value, not merged); with
  replication off it passes the job to the app's own adapter, an ordinary job.
- The replicator runs `Jobs.tick!` with the hooks, on every commit, apply and poll:
  this node's due jobs, an owner job if it's the owner, an any-node job if it wins
  the majority claim (`Claims#claim_job`: this node's grant plus the peers'; a
  node not answering is no grant); then in one transaction the row becomes
  `running` here and the app's backend gets `Jobs::RunJob`.
- `RunJob` performs the job from the row. A failure is counted on the row and
  raised to the backend, which retries it on this node; the 5th fails the row.
  Done or failed, the job's claims are withdrawn everywhere (a node that missed
  the withdraw frees them once the row isn't `running`). A job's own `retry_on`
  queues it again through the adapter: `pending`, for any node.
- Finished rows older than `keep` are deleted by each node itself (capture off).

### 14.5 Why not replicate the backend's own tables

Replicating, say, a skiplock namespace (`shared`) would need skiplock to change,
because as it is:

- a job's namespace is the **process's** (`Skiplock.namespace`), set when the job is
  queued: a web process can't queue one job in `shared` and another in the default;
- a worker can't be told to skip a job another node is running: declining it in the
  job itself makes skiplock record it as finished (and delete the row everywhere) or
  as failed;
- `running` and `worker_id` are per node, and skiplock's start-up reset of jobs
  "running without a worker" would undo another node's running job;
- cron jobs are always in the default namespace.

Keeping the backend local and putting the cluster's part in `admin.vs_jobs` avoids
all four, and works the same with any backend.

### 14.6 Files

A job that writes files on its node (a certificate) keeps the data in a replicated
row; each node writes its own copy from it (`vs_on_replicated`).

### 14.7 Status

The status page lists `admin.vs_jobs`: pending (and why: waiting for the owner, for a
majority), running (where), failed. The backend's own screens show the local `RunJob`
rows as usual.

## 15. Operations

- **Status pages** (built): under a Replication menu, for site admins only
  (read-only scaffolds over replication's own tables; registered only when
  replication is on, so an app without it has no such pages):
  - **Nodes**: each node's name, origin, state and address (never a
    password); for this node its state (and why, when stopped), held changes,
    transactions arriving in parts, open claims and conflicts still to report;
    for each peer whether it lacks any of this node's transactions and when it
    last answered.
  - **Conflicts**: those recorded here (this node's writes that lost, §9.7),
    newest first, with their detail and whether they're in the record's trail.
  - **Jobs**: the replicated jobs (§14): state, where they run or ran, attempts,
    the last error.

  Also `bin/rails vue_scaffold:replication:status`. Each peer's clock offset
  and this node's against the others' (§5.3) are shown with each node.
  (Not on the pages yet: per-origin lag in seconds.)
- **Health**: `GET /_vs/replication/health` (a Rack middleware): 200 when the
  node takes writes and is current, 503 otherwise; the body has the state and
  why, and per peer what it still lacks. For a load balancer (HAProxy,
  Cloudflare Load Balancing) and monitoring.
  - **Catching up** (status `catching_up`, 503, as built): a node back from an
    outage holds less than its peers, and users sent there would see stale data
    until it caught up. Its replicator compares what the peers it reached in the
    last 2 minutes hold with what it holds. Each hello records the peer's own
    latest transaction too, since that's what a returning node lacks most.
  - It counts only a peer that holds nearly everything it holds: one lacking
    under a tenth as much of this node's as this node lacks of the peer's. So a
    returning node, which wrote nothing while away, steps aside.
  - After a split heals, two sides that both wrote each lack the other's
    writes, so neither steps aside, and both serve while they exchange, as
    during the split. (Stepping aside on any lag would take every node out at
    once: with two nodes, or with three after one was split from two.) A side
    that wrote far less than the other does step aside.
  - Counts are exact because each origin's transactions are numbered from 1:
    `join` restarts the counter, which a copy inherits from its source.
  - It's catching up above 100 transactions behind and current again at 10 or
    fewer, so the lag of ordinary work never trips it. The state lives in
    `vs_state` (`behind`, `behind_at`, `catching_up_since`).
  - A starting replicator counts as catching up until it has heard from every
    peer, a minute at most, so an app up before its replicator doesn't answer 200
    at once.
  - Peers out of reach don't count, so a node cut off from all of them serves
    its side of a split. After a whole-cluster restart the nodes are briefly
    behind each other, for seconds.
  - Limits: catching up for 15 minutes raises the `catching_up` alert. After 30
    minutes health answers 200 all the same, so a node stuck behind still
    serves. A replicator that hasn't looked in 2 minutes (stopped) doesn't count
    as catching up.
- **Alerts** (built, `Replication::Alerts`, checked by the replicator every
  round): this node stopped; a peer not answering for 10 minutes (the
  replicator records each peer's last answer and error, `admin.vs_peer_status`,
  checking in with idle peers every poll); delivery to a peer paused; a peer
  lacking this node's changes for 15 minutes while answering; changes held for
  over an hour; replicated jobs failed in the last day (`jobs_failed`, on a
  single node too: which jobs, how many of each, the latest error, and that the
  failure is the job's own, not replication's). Kept in
  `admin.vs_alerts` (the Alerts page: those on first, cleared ones kept 30
  days) as each starts and clears, always (no setting turns that off), and
  emailed as §15.1 says: to `alerts: to` in replication.yml (`alerts_to`, the
  same). Without it they're recorded only, and the app, the replicator and
  `replication:status` warn; `to: []` is none, on purpose, without a warning. The email, "Replication check on <node>", says the setup checked: a
  single node (no peers, nothing replicated between nodes) or the active nodes. Also this node's clock off from the others' (`clock`, over 1 s;
  `clock_fault`, over 60 s; §5.3) and, for a day, a split whose clocks were
  found apart on reconnecting (`clock_split:<peer>`, §5.4). Also foreign keys of
  replicated tables with no index on their columns (`unindexed_fk`). Without
  one, each delete of a parent row, local or applied from a peer, scans the
  whole child table, so catching up after a split slows as tables grow. The soak
  test found this in its own schema. A partial index counts only when its one
  condition is that the key isn't null (`col IS NOT NULL`), which the delete's
  lookup implies. Attaching
  tables (`prepare!`, after migrations) warns about the same keys. Also writes
  refused for a unique value not claimed (`refused:<table>:<index>`, for a day
  after the last; §10): the app's processes keep each refusal
  (`Replication::Refusals`, `admin.vs_refusals`) with how often, since when and
  the app's line that wrote it, and the alert says the ways out. Found
  postgrid's dev node refusing an Office 365 sync's bulk writes every five
  minutes for a day, seen only in a job's error log. Also the table settings
  that differ from a peer's (`settings:<peer>`, from the latest consistency
  check: a node on other code, or not attached since a deploy). (Not yet: log
  size.)
- **Consistency check** (built, `Replication::Consistency`): are this node's
  replicated tables the same as a peer's? For each table, over the columns
  both replicate (local columns out, `__vs_sync__` in): both nodes hash their
  rows into 4,096 buckets by the id's last hex digits (65,536 over 20 million
  rows), an xor of md5s with a count; the rows of differing buckets are hashed
  one by one; then replication gets time to deliver what was on its way (both
  nodes at least where either was once the scan ended, up to 5 minutes: a
  row committed during the scan, read on one node and not yet on the other,
  is waited for too; waiting only for where they were when the check began
  reported such rows as mismatches, found in production on `admin.vs_jobs`'
  short-lived rows), and
  the rows that differed are compared again: still different and unchanged, a
  mismatch (table, id, missing here / missing there / which columns differ);
  changed meanwhile, busy (next time). Each side through peer functions
  (`vs_check_columns`, `vs_check_buckets`, `vs_check_rows`: `vs_peer` reads
  hashes, never tables), with the session settings that change how values
  print pinned (time zone, interval style, float digits, bytea). Each node
  checks the peers after it, by origin (each pair once), daily at `check_at`
  (03:30 by default, `false`: never) from the replicator, in a thread of its
  own; `vue_scaffold:replication:check` (PEER=, TABLES=) on demand. Results in
  `admin.vs_checks` (the Checks page, 90 days); a mismatch or a failed check is
  an alert. The check also compares the replicated tables' settings, as
  attaching left them (`vs_table_settings`: local columns, indexes opted out
  of claims, column groups, jsonb merged by key; tables replicated on one node
  only; a dropped table's row, kept for its log, isn't one: a node pruned, or
  a copy joined since, has none): nodes must agree, or a value one claims another takes unclaimed, and
  a column one keeps local another overwrites. Differences are kept with the
  check (`settings`) and alerted on; a peer without the function (mid-deploy)
  isn't compared. Each run reads every replicated row of both nodes once. What it
  doesn't do: repair (a mismatch is fixed by saving the row again on the node
  whose value is right: the newer version replicates).
- **Alert emails (§15.1)**, replication.yml's `alerts:`, the same on every
  node (the replicator reads it as it starts):

  ```yaml
  alerts:
    to: [ ops@example.org ]   # absent: recorded, not emailed (a boot warning); []: none
    delay: 30m                # on this long before it's emailed
    repeat: 24h               # emailed again while it lasts (0: never)
    level: all                # or critical
  ```

  An alert is emailed once it has been on for `delay`: one that clears sooner
  (a restart, a deploy's few minutes without a majority, a peer briefly
  behind) is on the Alerts page and nowhere else, and sends nothing when it
  clears either; only an alert that was emailed has its end emailed. Then
  again every `repeat` while it lasts. `level: critical` emails only the node
  or the data in trouble now (`Alerts::CRITICAL`: stopped, unreachable,
  paused, lacking, inconsistent, check_failed, clock_fault, catching_up,
  no_majority, primary_refused); the rest (settings, even_members, unindexed_fk, jobs_failed,
  refused...) stay on the Alerts page. Once per cluster, not once per node:
  each node checks on its own, so three nodes seeing a peer down once sent
  three emails, and three more when it came back. Now an alert another node
  can see too is emailed by a node only if no node before it (a lower
  origin) that it reaches has it on (`vs_alert_keys()`, a peer function, read
  at most once a minute): that node emails it. A pair's alerts (each naming
  the other: `settings`, `inconsistent`, `check_failed`, `primary_settings`,
  `clock_split`) count as one. So with every node reaching the others the
  first one tells; a node seeing what the others don't (a link only it has
  lost), or cut off from the nodes before it, tells too; and a node's own
  (`stopped`, `held`, `catching_up`, `clock`, `clock_fault`, `refused`) each
  node emails. A node before it on an older version (no function) counts as
  having nothing on.
- **The app's own alerts** are a component of their own
  ([app-alerts.md](app-alerts.md)): their table, page, settings and
  recipients, never replication.yml's. (Until 2026-12, `config.alerts`
  callables joined these and went to replication's recipients; that's gone,
  and assigning them raises at boot.)
- **Turning it off**: `vue_scaffold:replication:uninstall CONFIRM=yes` takes
  replication out of a database (triggers, version columns, its tables and
  menus); the data stays.
- **Backups** stay per node, for §12.4 only.

## 16. Security

- **The network**: WireGuard encrypts everything between nodes and admits only
  configured keys; PostgreSQL listens on the mesh and localhost only; the only
  public port is WireGuard's UDP port.
- **The `vs_peer` role**: SCRAM password (credentials, ≥ 32 chars), from the mesh
  subnet only, no table access, only the functions of §7.1. It can't run arbitrary
  SQL, bypass the conflict rules or tombstones, drop anything, or read beyond what
  the functions return. It can, by design, **write data**: a compromised node can
  deliver forged changes that every node applies, as any multi-master member can.
  The mesh and the role limit who can be a member, not what a member says.
  Rotation: set the new password on every node's role, then in credentials.
- **Revocations propagate like any change**: a disabled user or changed password
  takes effect elsewhere within the replication delay, and only after a split
  heals (§11.3).
- Applying is a trusted write (no user) for WriteGuard. Audits are created on the
  node where the change happened and replicated as they are.

## 17. Testing

The bulk of the work. A harness with three databases and three replicators on one
machine, connected over localhost as `vs_peer`, links cut through a proxy
(toxiproxy):

- **Convergence**: random concurrent writes on all three (overlapping columns,
  groups, deletes, restores, parents and children across nodes, after-the-fact
  unique clashes), then sync: every table identical everywhere (checksums).
  Property-based, many seeds, random delivery delays and duplicates.
- **Partitions**: cut one, two, all links; write on every side for a long time;
  heal: converged; relay works when two nodes only reach the third; a node dying
  for good after delivering to one peer only.
- **Commit order**: stamping under heavy concurrency never skips a seq.
- **Crashes**: kill a replicator or a database mid-apply: nothing applied twice or lost.
- **Restores**: a node restored from a dump, or point-in-time, is stopped; rejoin
  works; an old epoch is refused.
- **Clock skew**: a node 5 minutes fast: converged, flagged. A node's clock is
  moved for a test with `vs.clock_offset_ms` (`ALTER DATABASE ... SET
  vs.clock_offset_ms = '300000'`): the versions a node stamps and its commits'
  `at` follow it; nothing else reads it, and it's never set outside tests.
  The node off is flagged (`clock`/`clock_fault`) and the others aren't; two
  nodes: both; a split's clocks apart on reconnecting: recorded, an alert for
  a day, its close conflicts marked (`clock_test.rb`, and the replicator's in
  `replicator_test.rb`). The soak with `SOAK_SKEW` requires a's and c's clock
  alerts after every round, and none without skew.
- **Rolling migration**: a column added on one node first: paused, then resumed.
- **Claims**: many nodes claiming the same values (delays, nodes down, a claimant
  killed): never two rows with one value while every serving node reaches every
  other; in a split, exactly one keeps it after the heal (the first), and the
  maker of the other is notified.
- **Load**: a 250,000-row import on one node: lag, catch-up time, log size; two
  hours of split with heavy writes on both sides.
- The gem's suites with replication on (a cluster of one) show nothing visible changes.

**The soak test** (`test/replication/soak_test.rb`, `SOAK=<minutes>`): three
nodes with real replicator processes, each peer reached through a TCP proxy per
direction (cut, stalled, slowed), an app-like load on every node (rows,
children, merged jsonb, column groups, large values, 12,000-row transactions,
claimed unique values from a small pool, so splits make duplicates), and
faults every few seconds (replicators killed, links cut or stalled, a node cut
off, a database's connections terminated, a column added node by node). Every
few minutes: healed, converged, and every pair compared (the consistency check,
and every row and version). `SOAK_PROFILE=extended` adds long outages one at a
time (a node cut off for up to 45 minutes, all three apart, a node down for
up to an hour, a flapping link, a one-way cut, every node restarted at once and
back one by one). `SOAK_CLUSTERS=1` puts each node on a PostgreSQL server of
its own (crashed now and then: WAL recovery), `SOAK_SKEW` sets clocks apart
(`vs.clock_offset_ms`). Each round also checks a ledger (every insert and
delete acknowledged to the load holds on every node, but for what a lost
database alone had), that the others alert about a node out of reach past the
threshold, and that no alert is left once converged; `metrics.jsonl` records
each node's log, database size and replicator memory every minute, for slow
growth over long runs.

Since 2026-12-28 it also exercises routing and replicated jobs as a host app
would (each `SOAK_ROUTING=0` / `SOAK_APP=0` to leave out):

- every replicator votes (replication-routing.md), and a monitor reads every
  node's vote and exclusivity every second: two nodes exclusive at once for
  different primaries fails the run at once. After each heal, a primary backed
  by a majority must be back within 2 minutes of converging; at a quarter of
  heals every replicator is first restarted at once, as a deploy does;
- each node has an app process (ActiveRecord on its database) running
  `on_primary` blocks through its links: each takes a counter's next number
  under `FOR UPDATE` and inserts a row with it. Every acknowledged block's row
  must be on every node (but those a primary's lost database alone had), and
  no number may be taken twice within one primary's term (across a switch it
  may: the new primary can lack the old one's last writes, §1 of the routing
  design; counted). Within a term only where the primary's own database
  recorded the counter overwritten by another node's write between the two,
  with the clock note (§5.4): the old primary's missed writes, arriving late
  from a clock that went wrong during a split, won by last write wins and put
  the counter back (counted apart; a clock wrong before it is the floor's, §5.1);
- the replicators tick replicated jobs as the run task does: a cron job every
  minute must run once per slot for the cluster (each run in a log that
  outlives databases), and a slot after each heal must run.

What it found, each fixed with a test that fails without the fix:

- a primary 5 minutes ahead, cut off after its last `on_primary` blocks: the
  new primary (behind) took the counter on from before them; they arrived 20
  seconds later, won by last write wins and put its counter back, the same
  numbers taken twice in one term. The clock's floor (§5.1);

- a unique value settled by each node alone diverged where the winner was
  deleted before reaching a node: the settling node now logs the loser's delete
  (§10, `vs_log_settled`);
- two peers' batches applied side by side: a delete found no row while another
  batch's insert of it committed, leaving both; `vs_apply` now takes an
  advisory lock (one batch at a time), which also ends their deadlocks;
- a sender kept a table's column numbers for good: a migration while it ran
  killed it (and a sender now never dies of an unexpected error; a dead one is
  started again);
- the commit listener died with its connection (a database restart): delivery
  fell back to the poll;
- peer calls could wait for ever: keepalives and a TCP user timeout, a
  statement timeout at the peer and a deadline here;
- a failed peer was retried on every commit, not after its backoff;
- a node pruned what every node it knew of had, while another joined from a
  copy lacking it; sent the next transactions, the new node skipped the pruned
  ones (a delete among them) for good: the pruned horizon and `after` (§7.6);
- a table past 50 columns refused every insert (its row logged in one
  `jsonb_build_object`, and a function takes at most 100 arguments): built in
  calls of 50 pairs;
- (routing) a starting replicator with every node catching up (a cluster
  starting, a deploy restarting every replicator) voted for itself, each node
  apart, and kept its vote until failback: no primary for five minutes. With
  none fit, the first reached in priority; a vote no majority backs for
  `switch_after` moves to the candidate (routing §3.2);
- (jobs) a cron slot ran on two nodes: claims released everywhere at once
  while a voter's row was still `pending`; a lost claim's withdraw taking the
  winner's grant; a grant asked while the job's claimant was starting or ending
  it seeing it pending (§14.3);
- two joins a minute apart through two seeds were given one origin, and a
  registration was lost with a seed replaced soon after: joins are one at a
  time by agreement (§12.2);
- a copy not yet joined, restored at a lost node's address (still an active
  member), took a peer's batches and logged a settled delete as the node it
  was copied from, under a number that node had used: skipped by every other
  node for good. A database that isn't the one its node was made in (a copy
  not joined, a dump restored) now answers `copy` to `vs_hello` and refuses
  `vs_apply` (`vs_same_database()`), and a join counts it as out of reach;
- a copy's age was checked once, when its join began; a join that then waited
  completed with a copy past `keep`, and what it lacked was pruned everywhere;
- a claim's withdraw (a save that failed) asked each peer in turn with no
  limit: a peer gone silent mid-call held the save for good; now in parallel,
  each within the claim timeout.

The soak fails on any write refused that the load doesn't expect (a
foreign-key race, a deadlock, a node mid-rejoin): the wide-table refusals were
only counted at first.

The 5-day runs, how the soak shows convergence, and what the clean run
measured: [replication-soak.md](replication-soak.md).

## 18. Phases

1. Clock, capture, log, commit stamping; the replicator, `vs_hello`, `vs_apply`,
   positions; column rules (LWW, groups, merged jsonb), tombstones, held changes;
   two nodes; the harness with convergence tests; setup checks. Measure the cost
   of capture early (row vs statement triggers, a 250,000-row import, a burst of small writes)
   before building further.
2. Membership, relay, pruning, `join` from a copy, restore detection, `rejoin`,
   epochs; status page, health, alerts.
3. Foreign-key rules, conflict log and audits, hooks; schema pauses.
4. Unique claims, split-brain unique resolution, conflict notifications,
   `settled?` and `vs_wait_settled`.
5. Replicated jobs: `admin.vs_jobs`, the adapter, dispatch through the local
   backend, owner and any-node (majority claims), `vs_cron`.
6. A first host app on it: three nodes locally, then staging.
7. Binary diffs for large values changed in part (§6.2), if measurements show
   they're worth it.

## 19. Open questions

1. **Apply throughput**: one sender per peer, one batch in flight: about 7,000
   rows a second measured (§7.4). Enough for the first app's expected write rate; a
   set-based apply of inserts is the next step if real imports need more.
