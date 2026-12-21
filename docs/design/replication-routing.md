# Replication: routing to one primary (design)

Status: phase 1 built (§13): settings, votes, the election, leases and
`exclusive_until`, with alerts, health and the Nodes page. The app doesn't
route yet (phase 2). An optional mode of the
replication module ([replication.md](replication.md), "the design" below):
`routing: primary`. Every node's app sends its writes to **one elected
primary's PostgreSQL**, so the cluster behaves like one database for locks,
unique indexes and reading your own writes. The replication engine is
unchanged: capture, delivery, last write wins and convergence work as in
the design.

The default stays `routing: local` (the design, §8): every node writes to its
own database.

## 1. Why

Host apps rely on **pessimistic locks** (`lock!`, `with_lock`,
`SELECT … FOR UPDATE`, advisory locks) and **optimistic locks**
(`lock_version`). Both only mean something when every writer uses the same
server. With local writes they hold per node only: two nodes can each lock
"the same" row and both commit, and last write wins merges the result
afterwards. Routing to one primary gives those apps the guarantees they were
written for, except during a split, and then the app is told (§6).

**Not traditional primary/standby.** Patroni and the like exist because
PostgreSQL's physical replication can't merge two primaries' histories:
after a split one side's writes are thrown away (`pg_rewind`). That is why
they need a coordination store (etcd), a quorum and fencing to make sure
there's never a second primary. Here, a second primary is harmless for the
data: it's the local mode for a while, and the engine converges it (the
design, §11). So:

- choosing the primary is plain Ruby in each replicator, from what it can
  reach: no etcd, no consensus store, no fencing, no STONITH;
- a disagreement about who is primary (a split, a link that works one way,
  a flap) costs only the lock guarantee, for as long as it lasts, and §5
  makes sure the app knows when that is;
- no standby: every node is a full read/write copy, as now.

**Goals**

- One primary in normal operation, chosen and changed automatically.
- Locks and unique indexes behave as on one database whenever this node is
  **exclusive** (§5): on the majority side and agreeing on the primary.
- A split: every side keeps serving reads and writes and converges on heal;
  the minority, and both sides of a tie, refuse lock-dependent work with a
  simple error message.
- A node catching up serves users all the same, through the primary.
- Off by default; switching a cluster between modes is a config change and
  a rolling restart.

**Non-goals**

- Synchronous commit. A write committed on the primary reaches the others
  about one round trip later, as in local mode. Lost forever before that
  only if the primary's database is lost in that window (§9). Writes that
  matter can wait for a peer's copy before answering (`wait_delivered`, §6.1).
- Locks during a split. They're refused on the minority and both sides of a
  tie; the majority keeps them.
- Replacing the engine. Last write wins and claims stay, for splits.

## 2. The model

- Every node still has its own PostgreSQL with a full copy, and its own
  replicator delivering the changes made in it (the design, §7). On the
  primary, those are nearly all the cluster's writes; on the others, only
  what they wrote while on another primary (a split, a switch).
- Each node's **app** has connections to every node's PostgreSQL over the
  mesh, and sends each request's database work to the primary or to its own
  database (§4).
- The **primary** is chosen by each node's replicator on its own, from
  reachability, catching up and a configured priority (§3). Each replicator
  reads its peers' choices every few seconds with `vs_vote` (§5.2).
- **Exclusive** is a node's knowledge that a strict majority of the cluster,
  itself included, currently agrees on its primary and reaches it (§5). Lock
  guarantees hold exactly while the node is exclusive.

## 3. Choosing the primary

### 3.1 Configuration

```yaml
# config/replication.yml
production:
  node: fsn
  # ...
  routing:
    mode: primary            # local (default) | primary
    priority: [ fsn, hel, ie ]  # preferred order; default: by origin number
    reads: local             # local (default) | primary (§4.2)
    read_your_writes: 2s     # a session's reads go to the primary this long after it wrote
    lease: 10s               # a vote's lifetime (§5.2)
    switch_after: 15s        # the primary out of reach this long: choose another
    failback_after: 5m       # the preferred node caught up this long: back to it (false: never)
    guard_locks: true        # §6.3
    lock_max: 5s             # a guarded transaction's limit (§5.3)
```

`mode` and `priority` must be the same on every node: the replicator
compares a digest of the `routing` settings (mode, priority and timings) with
its peers' in each vote it reads (`vs_state.routing`, as `mode:digest`), and
while a peer it reaches differs it alerts (`routing_settings`) and votes for
no one (its app then routes to its own database and is
never exclusive).

### 3.2 The rule

Each round, every replicator computes its **candidate**:

> the first node in `priority` that is active, that this node reaches, and
> that isn't catching up (design §15, as reported in its vote).

A node always reaches itself, so there is always a candidate: a node cut off
from everyone chooses itself and serves its side.

**Changing the vote** (hysteresis):

- While the current primary is reachable and not catching up, keep it, even
  if a node earlier in `priority` is back (until failback, below).
- The current primary out of reach for `switch_after` (15 s): vote for the
  candidate. Not before the old vote's lease has run out (§5.2):
  `switch_after` is longer than `lease`, so normally that's already so.
- **Failback**: a node earlier in `priority` than the current primary has been
  reachable and caught up for `failback_after` (5 min): vote for it. Every
  node sees the same facts at about the same time, so they move together;
  the moment between, two nodes on different primaries, is harmless for the
  data and only shortens the exclusive time (§5).
- **Cluster start**: each replicator starts voting for no one, then for its
  candidate once it has heard from every peer, or after a minute (as catching
  up does, design §15). Nobody is exclusive until a majority agrees.

The vote is node-local state (`admin.vs_state`: `vote`, `vote_since`,
`vote_read_at`, `vote_withdrawn_at`), not replicated. Starting waits once,
when the replicator starts; afterwards a peer out of reach only counts
against it as a candidate.

### 3.3 Reachable

"Reaches" means the replicator's own connection to that node's PostgreSQL
answered a vote within the last 2.5 vote intervals (§5.2: a quarter of the
lease, at least a second; 6.25 s with the defaults). The app's connection to the primary uses the
same mesh path, so the two rarely disagree; when the app can't reach the
primary but the replicator can, the request fails as with any database
outage, and the next round's vote settles it.

## 4. Where the app's queries go

### 4.1 Connections

- The gem registers one **shard per node** on the app's connection class
  (`ApplicationRecord` and the gem's own models' base): each shard the
  node's database at its mesh address, with the app's own database role. Its
  own node's shard is the app's usual `database.yml` connection.
- Pools to other nodes are made lazily: in normal running an app process has
  two, its own database and the primary's.
- **Every entry point** chooses the shard: a Rack middleware for requests, an
  ActionCable wrapper for channel actions (the scaffold's commands run
  there), an `around_perform` for jobs, and the primary by default in the
  console and rake tasks. The replicator always uses its own database.
- The primary changes: requests that start afterwards go to the new one.
  A transaction in progress on the old one fails as with any database
  outage (the request answers an error or the job retries). The app reads
  the current primary from `vs_state`, cached a second per process.

**Server setup** (design §3.2) gains one `pg_hba.conf` line for the app's
role from the mesh: `host <database> <app role> 10.77.0.0/24 scram-sha-256`,
and the app's database password the same on every node (or one per node in
the credentials). `bin/rails vue_scaffold:replication:setup` prints it.

### 4.2 Reads

- `reads: local` (default): a request that is a GET or HEAD, and whose
  session hasn't written in the last `read_your_writes` (2 s), runs on its own
  node's database: reads at local speed, as now. Everything else (other
  methods, sessions that just wrote) runs on the primary. This is Rails'
  `DatabaseSelector`, with shards in place of roles.
- Writes made during a local-read request (a last-seen time, an audit) go to
  the local database: allowed, replicated as now, just not under the primary's
  locks. `lock!`, `with_lock` and `exclusive!` in such a request run on the
  primary (§6.3).
- `reads: primary`: every query on the primary. One database's behaviour
  exactly, at the cost of the round trip on every read (§8).
- A node **catching up** (design §15) reads from the primary too, whatever
  `reads` says, so its users don't see stale data. Its health answers 200:
  in this mode catching up doesn't take a node out of service.

### 4.3 A request the primary dropped

The primary can go away under a request: its server stops, the mesh link
drops, the database restarts. The replicators choose another primary only
after `switch_after` (15 s, §3.2). Meanwhile, a request is retried once, where
that can't make a write twice (as pg_lww_sync's middleware does):

- **Only connection failures** count: `ActiveRecord::ConnectionNotEstablished`,
  `ActiveRecord::ConnectionFailed`, `PG::ConnectionBad`, SQLSTATE class 08
  (connection exception) and 57P01–57P03 (the server shutting down or
  starting). Any other error is the request's own and is raised as it is.
- **Never sent** (`ConnectionNotEstablished`: the connection failed before
  the query went out): retried whatever the method, since nothing reached the
  database.
- **Possibly sent** (the connection dropped during a query or a transaction):
  retried only for GET, HEAD and OPTIONS. Their writes, if any, go to the
  node's own database (§4.2) and are safe to make twice (a last-seen time).
  A POST, PATCH, PUT or DELETE isn't retried: its transaction may have
  committed before the connection dropped. It answers 503 with
  `Retry-After: 15` and a translatable message
  (`vue_scaffold.replication.primary_lost`: "The server lost its connection
  to the database. Please check whether your change was saved, and try
  again."). Retrying a request that carries an `Idempotency-Key` header is
  possible later (§12).
- **Where to**: the node's own database, always reachable while the node
  serves (its health answers 503 otherwise). The retry runs there as a
  local-mode request: its writes replicate as in local mode, and lock-guarded
  work is refused (`exclusive!` checks that the connection is the voted
  primary's, §5.4).
- **Until the vote changes**: the process marks the primary unreachable for
  `switch_after`, so requests starting meanwhile go straight to the node's own
  database instead of each waiting on the dead connection. As soon as
  `vs_state` names a primary the process reaches (the new one, or the old one
  back), requests go there again. Users are served through the switch, reads
  a few seconds stale at worst, and see an error only for a write cut off
  mid-way.
- **ActionCable commands** follow the same rule (a command is a request: a
  read retried, a write answered with the message). **Jobs** don't retry
  here: they fail as with any database outage, and Active Job's own retries
  run them again after the switch.
- Logged once per process and switch (`primary <name> unreachable: serving
  from the local database until the vote changes`); the replicator's alerts
  cover the rest.

## 5. Exclusive: when locks hold

### 5.1 The rule

A node is **exclusive** when:

1. it has a vote, for primary `P`;
2. it reaches `P` now;
3. a **strict majority** of the cluster's active members, itself included,
   have a valid vote for `P` (§5.2), as this node knows directly from their
   votes as it read them (never relayed: a vote counts only from a node this
   one reaches).

Strict majority of the active members and witnesses (§11; leaving and
removed nodes don't count): 2 of 3, 3 of 4, 3 of 5. A tie (2 of 4, 1 of 2)
is not a majority.

| Situation | Reads and writes | Lock-dependent work |
|---|---|---|
| Every node connected | served, through the primary | allowed |
| Majority side of a split | served, through its primary (re-chosen within the majority if the old one was cut off) | allowed |
| Minority side | served, through a primary chosen within its side; converged on heal | refused (§6) |
| A tie: both sides | served, each through its own primary | refused on both sides |

**Why two sides can't both be exclusive.** Each node votes for one primary
at a time. Two exclusive nodes each count a majority of votes, two
majorities share at least one voter, and that voter voted for both nodes'
primaries, so they're the same primary. A link that works one way only (a
reaches b, b reaches c, a doesn't reach c) is covered by the same argument:
a and c can both be exclusive only if b's one vote is for both of their
primaries, which is then one server, whose locks hold.

### 5.2 Votes are leases

A vote is valid for `lease` (10 s), counted so that no two clocks are
compared:

- Node A's replicator asks B for its vote (`vs_vote`, every quarter of a
  lease, at least every second, on a connection of its own: a long delivery
  never holds a vote back), noting the moment it **sent** the request on A's
  monotonic clock, `t0`. B's answer carries B's vote.
- B promises not to change its vote until `lease` after the last read that
  carried it: `vs_vote` stamps `vote_read_at` in B's `vs_state` (B's database
  clock, the row locked so a read and a change are never concurrent).
- **Withdrawing first.** Its peers read B's vote every few seconds, so B
  could never wait out a lease after the last read. To change it, B first
  withdraws it (`vote_withdrawn_at`): from then on `vs_vote` answers no vote
  and stamps nothing. Once `now() - vote_read_at > lease`, B votes anew.
  Peers stop counting B's vote at its first answer of none; B stops counting
  itself at once (its `exclusive_until` cleared when it withdraws). A vote
  wanted again before the change (the old primary back) is kept: the
  withdrawal is dropped. From no vote, B votes at once (nothing promised).
- So B's vote was in force at some moment after `t0` and stays so for
  `lease` after that: A counts it valid until `t0 + lease`, on its own clock.

Only clock rates matter (a few parts per million), not offsets. A node's own
vote is valid while it hasn't changed it. Each second the replicator works out
`exclusive_until`: the earliest moment at which one of the votes making the
majority expires (and no later than the primary's own answer plus `lease`:
reaching it), or `nil`. It writes that to `vs_state` in its database's
clock, half a second short (the database's clock read a moment after the
monotonic one). A replicator that stops leaves it to lapse on its own.

### 5.3 The handover

The primary `P` is cut off alone at `t` (3 nodes):

1. P's last vote reads from b and c were sent before `t`, so P stops being
   exclusive by `t + lease` (10 s) at the latest. Guarded transactions on P
   are limited to `lock_max` (5 s, by `SET LOCAL transaction_timeout`,
   PostgreSQL 17+), so none outlives `t + lease + lock_max` (15 s).
2. b and c lose P at `t` and vote for b only after `switch_after` (15 s), so
   they become exclusive on b at `t + 15 s` at the earliest.
3. Between, nobody is exclusive: lock-dependent work is refused for those
   seconds, and nothing is locked on two primaries at once.

So the settings must keep `switch_after ≥ lease + lock_max`. The gem refuses
to start otherwise.

### 5.4 The same check, at the moment of use

`Replication.exclusive?` and `exclusive!` don't trust a cached answer: one
query on the connection about to be used, on the primary, checks that this
node's `vs_state` says `exclusive_until > now()` and names that same server
as primary. It's cheap and is made only on the lock paths (§6).

## 6. What host apps use

### 6.1 The API

```ruby
VueScaffold::Replication.exclusive?   # => true / false
VueScaffold::Replication.exclusive!   # raises Replication::NotExclusive unless exclusive
VueScaffold::Replication.on_primary { … }  # this block on the primary, whatever the request's reads
VueScaffold::Replication.wait_delivered(timeout: 5.seconds)  # true once a peer holds this session's last transaction
```

`wait_delivered` doesn't make a commit synchronous (a commit can't be
undone); it holds the answer until a peer has applied the session's last
transaction, from the positions the replicator already tracks (design §7.3).
For the writes an app can't afford to lose with the primary's disk (a
payment, an issued certificate). It matters most during a split: then
nothing the primary writes leaves it, and `false` after the timeout lets the
app say so ("saved, not yet copied").

- Replication off, or a cluster of one: always exclusive.
- `routing: local` with more than one node: `exclusive!` raises
  `Replication::NotRouted`, a developer error: locks are never cluster-wide
  in that mode, so a host app must not rely on them.

### 6.2 The refusal

`NotExclusive` carries a translatable message
(`vue_scaffold.replication.not_exclusive`), by default:

> This action is unavailable while the servers reconnect. Please try again
> in a few minutes.

- Controllers: the gem rescues it and answers **503** with that message
  (JSON or HTML as the request wants), and `Retry-After: 60`.
- ActionCable: the command's error reply with the same message, as other
  refused commands.
- Jobs: `vs_exclusive` in a job class (`retry_on NotExclusive, wait: 1.minute,
  attempts: :unlimited` underneath): a critical job waits out the split
  instead of failing.

### 6.3 Guarding locks automatically

With `guard_locks: true` (the default in primary mode), the gem calls
`exclusive!` itself, so an app written for one database gets the refusal
without changes:

- `lock!`, `with_lock`, `lock(true)` / `lock("FOR UPDATE …")` relations;
- saving a record that has `lock_version`;
- in a local-read request (§4.2), these run on the primary (`with_lock` opens
  its own transaction there). `lock!` inside a transaction already open on
  the local database can't move: it raises a developer error naming
  `on_primary`.
- A guarded transaction gets `SET LOCAL transaction_timeout = lock_max`
  (§5.3).

Advisory locks (`pg_advisory_lock`, and gems built on them) aren't visible
to the gem: call `exclusive!` first. The docs list the common gems.

## 7. What changes in the rest of the design

- **Unique claims** (design §10): unchanged at first. Later, measured first:
  skipping them on the primary while it's exclusive (§12.1).
- **Any-node jobs** (design §14.3): unchanged. Their majority claim already
  gives the same "one side only" guarantee. (A witness could grant those
  claims too, later.)
- **Job backends** (design §14): the backend's queue stays on the local
  database and the backend is used as is (skiplock's models inherit from
  `ActiveRecord::Base`, not the app's connection class, so they stay local).
  Two things follow, and the gem handles both in this mode:
  - enqueueing is no longer in the data's transaction (the data commits on
    the primary, the job row locally): the gem turns on Active Job's
    `enqueue_after_transaction_commit`, so a job is queued only once the
    primary's transaction committed, and a rolled-back one queues nothing;
  - a job's own database work runs on the primary (`around_perform`, §4.1), so
    it never reads a local copy the write hasn't reached yet.

  A crash between the primary's commit and the enqueue loses that job, as
  with any queue outside the data's transaction. Work that must not be lost
  is a replicated job (`vs_jobs`, written in the data's transaction).
- **ActionCable**: each command checks out its connection per action, so the
  wrapper (§4.1) chooses the shard per command, as for a request; a command
  started just before a switch is a request in flight (it fails if the old
  primary is gone; its locks are checked by `exclusive!`). Broadcasts go from
  the app process through the node's own cable adapter (Redis), not the
  database: routing doesn't change them.
- **Health** (design §15): no 503 for catching up in this mode (§4.2); the
  body gains `primary`, `exclusive`, `exclusive_until` and each peer's vote.
  503 only when the node can reach neither its own database nor the primary.
- **Alerts**: `no_majority` (this node not exclusive for 2 minutes: a split or
  a tie); `primary_disagree` (peers this node reaches vote for different
  primaries for 2 minutes); `routing_settings` (§3.1).
- **Status page**: the primary, each node's vote and whether this node is
  exclusive.

## 8. Latency

What a request on a node that isn't the primary pays, measured on postgrid
in development (10,418 requests; statements sent to PostgreSQL, the query
cache's hits excluded; Rails doesn't count BEGIN and COMMIT, about 2 more per
writing transaction):

| | Requests | Median | p90 | p99 |
|---|---|---|---|---|
| All | 10,418 | 10 | 14 | 21 |
| GET | 9,959 (96%) | 10 | 14 | |
| POST, PATCH, PUT, DELETE | 459 (4%) | 10–12 | 13–17 | |

At 25 ms between nodes:

- `reads: local`: about 300 ms more on writing requests (4%), none on the rest;
- `reads: primary`: about 250 ms more on the median request, 350 ms at p90.

At 80–100 ms (other continents), `reads: primary` adds about a second per
request: keep reads local, and put the primary (first in `priority`) where
most users are.

## 9. Failures

| What happens | What the nodes do |
|---|---|
| The primary's PostgreSQL stops | out of reach for everyone: after 15 s the next in priority; meanwhile requests served from each node's own database, reads retried, writes cut off mid-way answered 503 (§4.3); back and caught up for 5 min, failback |
| The primary's app server stops, its database still up | nothing changes: the others use its database |
| A link flaps | the primary is kept while reachable; failback needs 5 min of steady reach |
| A link works one way | votes count only from nodes reached; exclusivity holds only where a majority agrees (§5.1) |
| A split | each side chooses within itself; the majority stays exclusive; converged on heal (design §11) |
| Whole-cluster restart | no votes until every peer is heard from or a minute; then the first in priority |
| The primary's database lost | rejoin (design §12.3); catching up, so not chosen until caught up |
| A node's clock wrong | votes don't compare clocks (§5.2); last write wins does (design §5) |

**Durability.** A write committed on the primary and lost with its database
before the primary delivered it (a round trip, normally; the whole split,
during one) is lost, as a local write is in local mode. `wait_delivered`
(§6.1) is for the writes that matter.

## 10. Testing

- Unit: the candidate rule, hysteresis and failback; the lease arithmetic
  with a fake monotonic clock; `exclusive_until`; settings checks.
- The harness (design §17): clusters in primary mode; a split of one from
  two and of two from two (a tie); a one-way link; the primary cut off and
  back.
- **Soak profile** `SOAK_ROUTING=primary`, with a lock invariant: on every
  node, writers increment counter rows under `with_lock` (and under
  `lock_version`), each counting the increments that committed. Afterwards,
  a counter equals the increments committed while their node was exclusive
  plus those committed outside it and merged; no increment made while
  exclusive is ever lost. Refusals during splits are counted, not failures.
  Plus the existing faults and convergence checks.

## 11. The witness

A cluster of two data nodes has a tie in every split, so lock-dependent work
stops on both sides until they reconnect. A **witness** is a third member
that only votes: with it, one side holds 2 of 3.

**No program of its own: a small PostgreSQL on the mesh.** Votes are read
through PostgreSQL already (a replicator calls the peer's `vs_vote`). A data
node judges who is primary because it reaches the others and serves users;
a witness does neither, so it doesn't judge: it gives its one vote
consistently, and that's a SQL function.

- **Its vote is a lease that nodes ask for**:
  `vs_witness_vote(primary, node)`. Granted when the witness holds no vote,
  when its vote has expired (unrenewed for `lease`, on the witness's own
  database clock), or when asked for the primary it already backs; then it
  renews. Asked for another primary while its vote is live: refused, with the
  primary it backs. Each replicator that reaches it asks every round for its
  own vote's primary.
- Read like any vote (§5.2): the asker counts it valid until the moment it
  sent the request plus `lease`; the witness stamps `vote_read_at` and keeps
  its vote at least `lease` after the last grant or read.
- **A split of one from one**: the side that reaches the witness holds its
  vote, 2 of 3; the other isn't exclusive. Both sides reach it but not each
  other: the first keeps it while it renews, the other is refused, one
  majority. Neither reaches it: both wait, as a tie does.
- **Setup**: any small server in a third place (a cheap VPS, or a server
  already running PostgreSQL), with WireGuard and PostgreSQL; the `vs_peer`
  role and `pg_hba.conf` line as for a node (design §3.2).
  `bin/rails vue_scaffold:replication:witness HOST=… ` (run from any node)
  installs one schema (`admin.vs_witness`: the vote; two functions) and
  registers it in membership with `state: witness`, its address and no
  origin. No Ruby, no app, no data there; nothing to deploy when the app
  changes.
- It counts as a member only for majorities (§5.1): never sent changes,
  never a primary, not in `priority`. Its own alerts are a data node's: a
  witness not answering for 10 minutes. Removing it is removing a node
  (design §12.6).
- Later, if wanted: granting any-node job claims (design §14.3), so two data
  nodes and a witness run those jobs with one data node down.

A standalone service (in Go, as maild is) would do the same, but the
replicators would then speak a second protocol besides PostgreSQL's; the
PostgreSQL witness needs nothing new on the nodes' side.

## 12. Settled questions

1. **Skipping unique claims while exclusive** (later, measured first). A save
   setting a unique value asks every live node first: one parallel round
   trip (25–45 ms). On the exclusive primary, its unique index already
   serialises every writer of the majority; a write on another primary (a
   minority, a switch) still claims, and the primary refuses that claim for a
   committed row with the value. The gap: a row not committed yet when the
   other primary's claim arrives, settled after the fact as a split is, and
   possible only while two primaries reach each other (the seconds of a
   switch). When built: the capture trigger skips the claim check only when
   its database is the primary and its own `exclusive_until` is at least
   `lock_max` away, the transaction kept within by `transaction_timeout`.
   Worth it only for apps that set unique values often (postgrid: aliases,
   mailboxes, logins, rarely).
2. **No `sync` setting**: `wait_delivered` per call (§6.1). A commit can't be
   made synchronous after the fact, and the real exposure is a split, not a
   round trip.
3. **The witness**: a PostgreSQL with one schema, no service (§11).
4. **ActionCable**: the shard per command (§7). Closed.
5. **Job backends**: enqueue after commit, the job's work on the primary, the
   queue local (§7).
6. **Retrying writes cut off mid-way** (later, if asked for): a request with
   an `Idempotency-Key` header, its key and answer kept (replicated) for a
   day, could be retried on any node and answered from the record when it
   had committed (§4.3).

## 13. Phases

1. Settings, the vote (`vs_state`, `vs_vote`), the candidate rule, leases,
   `exclusive_until`; alerts, status, health. Unit tests. **Built**
   (`routing.rb`, `voting.rb`; `test/replication/routing_test.rb`,
   `voting_test.rb`).
2. Shards per node, the middleware, ActionCable and job wrappers, reads and
   `read_your_writes`, catching up through the primary, the retry of a
   dropped request (§4.3).
3. `exclusive?`/`exclusive!`/`on_primary`, `NotExclusive` and its handling,
   `vs_exclusive` jobs, `guard_locks`.
4. Harness tests, the soak profile and its lock invariant; postgrid on it,
   three nodes locally, then staging.
5. The witness (§11) and `wait_delivered` (§6.1).
6. Skipping claims while exclusive (§12.1), if measurements call for it.
