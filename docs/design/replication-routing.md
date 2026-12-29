# Replication: one primary, on demand (design)

Status: the election (§3, §5), `on_primary` (§4, §6) and the witness (§10)
built. An addition to the replication module ([replication.md](replication.md),
"the design" below).

Every node keeps writing its own database at local speed: multi-master, last
write wins, as the design describes. Some code needs one database's
guarantees instead: a row lock that keeps out every other writer, a check
that must see the latest value, a counter that mustn't be merged. For those
blocks, and only them:

```ruby
VueScaffold::Replication.on_primary do
  invoice.lock!                          # read again on the primary, and locked there
  invoice.update!(paid: true)
  ReceiptJob.perform_later(invoice.id)   # queued on the primary, with the data
end
```

the block's database work runs on **one primary** the replicators elect,
while a majority of the cluster agrees on it. Everything outside blocks stays
local.

## 1. Why, and not cluster-wide

Host apps rely on **pessimistic locks** (`lock!`, `with_lock`,
`SELECT … FOR UPDATE`, advisory locks) and on checks against the latest
value. With local writes they hold per node only: two nodes can each lock
"the same" row and both commit, and last write wins merges the result.

Sending **every** write to one primary (a cluster-wide mode, drafted here
first) would give those guarantees everywhere, at a round trip per statement
on every writing request: the latency multi-master exists to avoid. Nobody
would choose it over one database. So the primary is **on demand**: the few
blocks that need it pay the round trip (and accept a wait during a switch,
§4.2); the rest of the app doesn't.

**Not traditional primary/standby.** Patroni and the like need a
coordination store (etcd), a quorum and fencing because PostgreSQL's
physical replication can't merge two primaries' histories. Here every node is
a full read/write copy all the time; the primary is only where blocks run.
Choosing it is plain Ruby in each replicator, from what it can reach: no
etcd, no fencing. A disagreement about who is primary (a split, a one-way
link, a flap) costs only the blocks, refused for as long as it lasts (§5).

**Goals**

- One primary in normal operation, chosen and changed automatically.
- A block runs only while this node is **exclusive** (§5): on the majority
  side and agreeing on the primary. Two blocks on different primaries never
  run at the same time.
- A split: every node keeps serving reads and writes (as always) and
  converges on heal; blocks wait (`timeout`) and are refused on the minority
  and on both sides of a tie.

**Non-goals**

- Synchronous commit: a block's writes reach the other nodes about one round
  trip later, as any write of the primary's.
- Blocks during a split: refused where no majority agrees.
- Code tied to one node (its files, its services) in a block: the block's
  Ruby runs where it's called, its database work on the primary; a job
  enqueued in a block runs on the primary's workers. Work that must run on a
  given node is a `vs_replicated` job with an owner, or cron (design §14).

## 2. The model

- Every node has its own PostgreSQL with a full copy, and its replicator
  delivering its changes (the design, §7).
- Each replicator also **votes** for a primary (§3), reading its peers'
  votes every few seconds, and records in its own `vs_state` its vote and
  until when it's **exclusive**: a strict majority of the cluster, itself
  included, agrees on that primary and reaches it (§5).
- `on_primary` (§4) reads that from the local database, and runs the block
  on the primary's database through a connection of the app's own.

## 3. Choosing the primary

### 3.1 Configuration

```yaml
# config/replication.yml
production:
  node: fsn
  # ...
  primary:                     # every key optional
    priority: [ fsn, hel, ie ] # preferred order; default: by origin number
    lease: 10s                 # a vote's lifetime (§5.2)
    switch_after: 15s          # the primary out of reach this long: choose another
    failback_after: 5m         # the preferred node fit this long: back to it (false: never)
    lock_max: 5s               # a block's transaction at most (§5.3)
    timeout: 3s                # how long on_primary waits for exclusivity by default (§4.2)
    locks_outside: log         # a row lock outside on_primary (§6.3): log | raise | ignore
```

`priority` and the timings must be the same on every node: each vote carries
a digest of them (`vs_state.routing`), and while a peer it reaches differs a
node alerts (`primary_settings`) and votes for no one, so blocks are refused
until the settings agree. `timeout` and `locks_outside` are each node's own.
`switch_after` must be at least `lease + lock_max` (§5.3); the gem refuses to
start otherwise.

### 3.2 The rule

Each round, every replicator computes its **candidate**:

> the first node in `priority` that is active, that this node reaches, and
> that isn't catching up (design §15, as reported in its vote).

A node always reaches itself, so there is always a candidate: a node cut off
from everyone chooses itself (it won't be exclusive alone, §5).

**Changing the vote** (hysteresis):

- While the current primary is reachable and not catching up, keep it, even
  if a node earlier in `priority` is back (until failback, below).
- The current primary out of reach for `switch_after` (15 s): vote for the
  candidate. Not before the old vote's lease has run out (§5.2):
  `switch_after` is longer than `lease`, so normally that's already so.
- The current primary reached but catching up: kept for a minute
  (`CATCHING_GRACE`, the longest a replicator just started counts as
  catching up, design §15), then the candidate.
- **No node fit** (every replicator just started, all catching up): the
  candidate is the first node in `priority` that is reached and active, the
  same for every node, not each node itself (found by the soak: three nodes,
  three votes, no primary until failback).
- **A vote no majority backs** for `switch_after`: the primary a strict
  majority of the other nodes (and witnesses) back already, when this node
  reaches it; with none, the candidate. Hysteresis keeps a primary that works;
  a vote without a majority keeps nothing (votes split by faults, a node back
  from a split's minority side or a reboot on its own vote). The majority's
  primary first: the first in priority, back from maintenance or a reboot
  while the others had moved on, is fit, so its own candidate, and stayed on
  itself until failback, five minutes apart (`primary_disagree`); it joins
  the others after `switch_after`, and failback brings everyone back to it.
  Not at once: a failback moves the nodes one by one, and a node just moved
  would go back to the others' old primary before they followed.
- While the current primary is reached, it's left only for a candidate that
  is fit itself. With no node fit, the candidate would be this node, unfit
  too: found in the VPN app (2026-12-28), when a deploy restarted every
  replicator at once and all three were catching up past `switch_after`, each
  voted for itself, and no majority held until failback (5.5 minutes). Out of
  reach, the candidate as ever (a node cut off serves its side).
- **Failback**: a node earlier in `priority` than the current primary has been
  reachable and caught up for `failback_after` (5 min): vote for it. Every
  node sees the same facts at about the same time, so they move together;
  the moment between, two nodes on different primaries, only shortens the
  exclusive time (§5).
- **Cluster start**: each replicator starts voting for no one, then for its
  candidate once it has heard from every peer, or after a minute (as catching
  up does, design §15). Nobody is exclusive until a majority agrees.
  A replicator **restarted** with a vote (kept in `vs_state`) keeps it while it
  waits: it chooses nothing new, so that's safe, and it's exclusive again as
  soon as its peers' votes back it. Withdrawn, every restart cost up to a
  minute without a primary while a node was down (found by the soak).

The vote is node-local state (`admin.vs_state`: `vote`, `vote_since`,
`vote_read_at`, `vote_withdrawn_at`), not replicated. Starting waits once,
when the replicator starts; afterwards a peer out of reach only counts
against it as a candidate.

### 3.3 Reachable

"Reaches" means the replicator's own connection to that node's PostgreSQL
answered a vote within the last 2.5 vote intervals (§5.2: a quarter of the
lease, at least a second; 6.25 s with the defaults). The app's connection to
the primary uses the same mesh path, so the two rarely disagree; when the
app can't reach the primary but the replicator can, `on_primary` retries
until its timeout (§4.2), and the next round's votes settle it.

## 4. Running a block

### 4.1 Where its queries go

- The gem switches **`ActiveRecord::Base`** to a shard for the primary's
  database for the block: every query in it goes there, the app's models,
  the gem's own and the job backend's alike (a job enqueued in the block is
  in the primary's queue, in the same transaction as the data). The shard is
  the app's own database settings (its role and password, the same on every
  node) at the primary's mesh address (`vs_nodes`), made the first time it's
  used; a process has a connection to the primary only once a block needs
  one.
- **So the app's role must be able to sign in from the mesh**, not only the
  replicator's: a `pg_hba.conf` line for it from the other nodes, and a
  password. An app that signs in over the socket with no password (peer
  authentication) and lets only the peer role in from the mesh can't reach
  the primary from any other node: there, blocks with `or_here` run on that
  node and the rest are refused (found in production: the first host app's
  sending limits, counted on the primary, fell back on every other node).
  Each node's replicator tries the connection every minute and raises
  `primary_refused:<node>` (critical, the node's own) with PostgreSQL's
  reason, and `vue_scaffold:replication:status` shows it. (Rails raises
  `NoDatabaseError`, "Database not found", for a `pg_hba.conf` refusal too:
  the gem counts it as out of reach, and logs PostgreSQL's words.)
- On the primary itself, the block runs on its own database.
- **One transaction** on the primary, limited to `lock_max` by
  `SET LOCAL transaction_timeout` (PostgreSQL ends the session when it's
  over: a COMMIT arriving later is refused), and checked before COMMIT. Its
  first query checks that the database reached is the one voted for, of this
  cluster (`vs_state`: origin and epoch).
- Started inside a transaction already open on this database: refused
  (`ArgumentError`): its locks would last until the outer transaction ends,
  past `lock_max`. Call it before the save, not in its callbacks.
- Nested: the outer block's. Replication off, or a node without peers: the
  block runs in a transaction on this database, as on one server.

### 4.2 Waiting, refusing, and a primary lost partway

- **Before the block runs**: this node not exclusive (with `lock_max` to
  spare, §5.3), or the primary's database out of reach: tried again every
  200 ms until `timeout` (the call's `timeout:` in ms, or the setting, 3 s),
  then **`NotExclusive`** (with `or_here: true`, the block runs on this node's
  database instead, §6.1). A block may wait a few seconds; that's the price
  of one database's guarantees, and it rides out a switch.
- **Once the block has started it's never run again.** The primary's
  connection lost partway: **`PrimaryLost`** (it may have committed if the
  connection dropped at COMMIT, as with any database). The block over
  `lock_max`: rolled back, `NotExclusive`.
- Controllers answer both with **503** and the message (`NotExclusive` with
  `Retry-After: 60`), as JSON or text; WebSocket commands with the same
  status and message. Jobs: `retry_on VueScaffold::Replication::NotExclusive`.

## 5. Exclusive: when a block may run

### 5.1 The rule

A node is **exclusive** when:

1. it has a vote, for primary `P`;
2. it reaches `P` now;
3. a **strict majority** of the cluster's active members, itself included,
   have a valid vote for `P` (§5.2), as this node knows directly from their
   votes as it read them (never relayed: a vote counts only from a node this
   one reaches).

Strict majority of the active members and witnesses (§10; leaving and
removed nodes don't count): 2 of 3, 3 of 4, 3 of 5. A tie (2 of 4, 1 of 2)
is not a majority: an even number of voting members can split into a tie,
and then blocks stop everywhere until the nodes reconnect; a witness (§10)
makes the count odd.

| Situation | Reads and writes | `on_primary` blocks |
|---|---|---|
| Every node connected | each node's own database, as always | run on the primary |
| Majority side of a split | the same | run on its primary (re-chosen within the majority if the old one was cut off) |
| Minority side | the same; converged on heal | refused after `timeout` |
| A tie: both sides | the same | refused on both sides |
| No majority anywhere | the same | refused everywhere |

**Why two sides can't both be exclusive.** Each node votes for one primary
at a time. Two exclusive nodes each count a majority of votes, two
majorities share at least one voter, and that voter voted for both nodes'
primaries, so they're the same primary. A link that works one way only (a
reaches b, b reaches c, a doesn't reach c) is covered by the same argument.

### 5.2 Votes are leases

A vote is valid for `lease` (10 s; at least 4 s: votes are read every
quarter lease or second, exclusivity worked out every second and written
half a second short, so up to 2.5 s of a lease goes before it's renewed;
under 4 s the primary lapsed for part of every second), counted so that no two clocks are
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

### 5.3 A block within its node's exclusivity

A block **starts** only while `exclusive_until` is at least `lock_max` away,
and its transaction lasts at most `lock_max` (§4.1). So every block ends
before the exclusivity it started under. No other node can be exclusive on
another primary before that moment: any other majority shares a voter whose
promise (§5.2) lasts at least as long. Hence two blocks on two primaries
never overlap, whatever happens meanwhile:

- **Half the nodes lost 500 ms into a block, no majority left anywhere**: the
  block finishes on the primary (if this node still reaches it) within
  `lock_max`; afterwards nobody is exclusive, and new blocks are refused
  everywhere after their `timeout`. Reads and writes outside blocks go on.
- **The primary on the minority side partway**: blocks running on it finish
  within `lock_max`; the majority votes for another only after `switch_after`
  without reaching it (and each voter's withdrawal and lease, §5.2), so its
  first block starts after the old ones ended. The minority nodes, the old
  primary included, refuse blocks from then on.
- **The primary unreachable from the block's node partway**: the block's next
  query fails, `PrimaryLost` (§4.2); on the primary the transaction rolls back
  when the connection drops, or at `lock_max`.

The settings keep `switch_after ≥ lease + lock_max`: the primary cut off
alone at `t` stops being exclusive by `t + lease`, its last block ends by
`t + lease + lock_max`, and the others vote anew at `t + switch_after` at
the earliest.

### 5.4 The check at the moment of use

`on_primary`, `exclusive?` and `exclusive!` read this node's `vs_state` (one
query on its own database): `exclusive_until > clock_timestamp() + lock_max`
and the vote. The replicators keep it current; nothing is asked of the other
nodes when a block starts.

## 6. What host apps use

### 6.1 The API

```ruby
VueScaffold::Replication.on_primary { … }                 # waits up to the setting's timeout (3 s)
VueScaffold::Replication.on_primary(timeout: 10_000) { … }  # up to 10 s (ms)
VueScaffold::Replication.on_primary(timeout: 0, or_here: true) { … }  # no primary now: here instead
VueScaffold::Replication.locally { … }   # a lock meant for this node's database alone
VueScaffold::Replication.exclusive?   # => true / false (no peers or replication off: true)
VueScaffold::Replication.exclusive!   # raises NotExclusive unless exclusive
```

- Records loaded before the block were read on this node: reload them inside
  (`lock!` does), or the block works on a local copy.
- `or_here: true`: when no primary answers within the timeout, the block
  runs on this node's database instead (in a transaction, logged), for
  work better done with this node's guarantees than not at all: a count
  kept cluster-wide whenever it can be (postgrid's hourly sending limits),
  a one-time code's single use (the gem's sign-in). Never after the block
  started on the primary: `PrimaryLost` as ever.
- Writes in the block reach this node like any write of the primary's,
  about one round trip later: the rest of the request reading them back
  locally may not see them yet.

### 6.2 The refusal

`NotExclusive` carries a translatable message (`replication.not_exclusive`),
by default:

> This action is unavailable while the servers reconnect. Please try again
> in a few minutes.

`PrimaryLost` (`replication.primary_lost`): "The server lost its connection to
the database. Please check whether your change was saved, and try again."
Both answer 503 (§4.2).

### 6.3 Locks outside a block

In a cluster, a row lock outside `on_primary` holds on this node's database
only, so other nodes' writers aren't kept out: almost always a mistake. The
gem watches the app's statements (`sql.active_record`) for `FOR UPDATE` /
`FOR SHARE` (`lock!`, `with_lock`, `lock` relations) outside a block on a
node with peers, and per `locks_outside` logs it (production's default, once
an hour per statement), raises `LockOutsidePrimary` (development and test),
or ignores it. Not flagged: the job queue's polling (`SKIP LOCKED`: local by
nature), replication's own tables, and locks in `Replication.locally { }`:
one meant for this node's database alone (what it guards is this node's, a
job in its own queue; or the work is too long for `lock_max`, many rows
over a cross-site round trip each). Advisory locks aren't seen: take them
in a block.

## 7. What it shows, and the rest of the design

- **Health** (design §15): the body gains `primary`: the primary,
  `exclusive`, `exclusive_until` and each peer's vote.
- **Alerts**: `no_majority` (this node not exclusive for 2 minutes, or its
  replicator not voting: blocks refused here); `primary_disagree` (peers this
  node reaches back different primaries for 2 minutes); `primary_settings`
  (§3.1); `witness_unreachable` and `even_members` (§10); `primary_refused`
  (this node's app role can't open the primary's database, §4.1).
- **Nodes page**: the primary, whether this node is exclusive, each peer's vote.
- **Unique claims** (design §10), **any-node jobs** (§14.3), the job backend
  and Action Cable: unchanged.
- **PostgreSQL 18+** (`transaction_timeout`): the gem's minimum.

## 8. Latency

A block on a node other than the primary pays a round trip per statement
(25–45 ms between the nodes here), plus the transaction's BEGIN/COMMIT, plus
the first connection to the primary in a process. Its wait for exclusivity
is normally nothing (§5.4); during a switch, up to `timeout`.

## 9. Testing

- Unit (`test/replication/routing_test.rb`): the candidate rule, hysteresis
  and failback, starting, majorities and ties, settings.
- Voting (`voting_test.rb`, three databases): the first in priority chosen;
  the primary cut off, the others switch, it stays alone and not exclusive;
  failback; a monitor sampling every 0.1 s never finds two nodes exclusive on
  different primaries.
- Blocks (`primary_test.rb`): the work on the primary in one transaction;
  locks from two nodes' blocks serialised on the primary; refused after the
  timeout, run once exclusive again; over `lock_max` rolled back; on the
  primary itself; inside an open transaction refused; nested; a lock outside
  a block raised; the primary lost partway, never run twice.
- The soak (design §17): every replicator voting, a monitor for two primaries
  at once, a primary back within two minutes of every heal (a deploy
  restarting every replicator at some), and an app process per node running
  blocks that take a counter's next number under `FOR UPDATE`: every
  acknowledged block's row on every node, no number twice within one term (a
  new primary may lack the old one's last writes: counted, §1's non-goal;
  within a term only after those writes arrive late from a clock that went
  wrong during a split and win by last write wins, the conflict and its clock
  note recorded on the primary; a clock wrong before is the floor's,
  replication.md §5.1).

## 10. The witness

A cluster of two data nodes has a tie in every split, so `on_primary` blocks
stop on both sides until they reconnect; four nodes can split two and two.
A **witness** is a member that only votes: with it, one side holds 2 of 3.

**No program of its own: a small PostgreSQL on the mesh.** Votes are read
through PostgreSQL already (a replicator calls the peer's `vs_vote`). A data
node judges who is primary because it reaches the others; a witness doesn't
judge: it gives its one vote consistently, and that's a SQL function
(`witness.rb`).

- **Its vote is a lease that nodes ask for**:
  `vs_witness_vote(epoch, primary, node, lease_ms)`. Granted when the witness
  backs no one, when its vote has gone unrenewed for `lease` (on the
  witness's own database clock), or when asked for the primary it already
  backs: then renewed. Asked for another primary while its vote is live:
  refused, answering the primary it backs. Each data node's replicator asks
  every vote interval for its own vote's primary (not while withdrawing it,
  §5.2: then it only looks).
- Read like any vote (§5.2): the asker counts it valid until the moment it
  sent the request plus `lease`; the witness keeps it at least `lease` after
  its last renewal, so it never changes within a promise.
- **A split of one from one**: the side whose primary the witness backs keeps
  renewing it, 2 of 3; the other asks for its own primary, is refused, and
  isn't exclusive. Neither reaches it: both wait, as a tie does.
- **Setup**: any small server in a third place (a cheap VPS, or a server
  already running PostgreSQL 18+), with WireGuard and PostgreSQL; a database
  for it and the `pg_hba.conf` line as for a node (design §3.2). From any node:

  ```
  bin/rails vue_scaffold:replication:witness NAME=w1 ADDRESS=10.77.0.9[:port][/database]
  ```

  installs its schema (`admin.vs_witness`: the vote; the function, granted to
  the peer role, whose password it sets) and records it in membership with
  state `witness`, its address and an origin number of its own (never used
  for changes). `ADMIN=<conninfo>`: who installs it (default: this app's
  database user). No Ruby, no app, no data there; nothing to deploy when the
  app changes.
- It counts as a member only for majorities (§5.1): never sent changes, never
  a candidate, not in `priority`, not waited for at a replicator's start, its
  vote never a disagreement or a settings difference. Removing it is removing
  a node (`vue_scaffold:replication:remove NAME=w1`).
- **Alerts**: `witness_unreachable` (not answering for 10 minutes); and,
  whatever the witnesses, `even_members` (an even number of voting members:
  a split into halves leaves no majority).
- Later, if wanted: granting any-node job claims (design §14.3), so two data
  nodes and a witness run those jobs with one data node down.

A standalone service (in Go, as maild is) would do the same, but the
replicators would then speak a second protocol besides PostgreSQL's; the
PostgreSQL witness needs nothing new on the nodes' side.

## 11. Settled questions

1. **On demand, not cluster-wide** (§1): a mode sending every write to the
   primary was drafted and dropped; blocks only.
2. **Shards on `ActiveRecord::Base`**, not the app's `ApplicationRecord`: a
   block's work, the gem's own queries included, is one transaction on one
   database. The job backend isn't pinned to the local database: a job
   enqueued in a block is the primary's, with its data.
3. **Retrying before refusing**: up to `timeout`, then 503 (§4.2).
4. **Votes withdrawn before they change** (§5.2): peers read votes every few
   seconds, so waiting out a lease after the last read would never end.
5. **PostgreSQL 18+** for the whole gem (simpler testing, `transaction_timeout`).
6. **The witness**: a PostgreSQL with one schema, no service (§10).
7. **`wait_delivered`** (a block's commit held until a peer has applied it):
   later, if asked for.

## 12. Phases

1. Settings, the vote (`vs_state`, `vs_vote`), the candidate rule, leases,
   `exclusive_until`; alerts, status, health. **Built** (`routing.rb`,
   `voting.rb`).
2. `on_primary`, `exclusive?`/`exclusive!`, `NotExclusive`/`PrimaryLost` and
   their 503s, locks outside blocks. **Built** (`primary.rb`).
3. The witness (§10). **Built** (`witness.rb`; `test/replication/witness_test.rb`).
4. A soak profile for blocks; postgrid on it, three nodes locally, then staging.
