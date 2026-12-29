# The 5-day soak

Notes on the long soak of replication: how the test shows that nodes
converge, the four 5-day runs it took to get a clean one, and what the clean
run measured. The design is [replication.md](replication.md); the soak test
itself is described in its §17.

## How the test shows convergence

`test/replication/soak_test.rb` runs real replicator processes, one per node,
against real PostgreSQL databases. It never mocks the replicator, the network
or the database: each node reaches each peer through a TCP proxy of its own,
one per direction, which the test can cut, stall or slow.

The run is a series of **rounds** (30 minutes each in these runs). In each:

1. **Load and faults.** An app-like load writes on every node at once: rows,
   children, merged jsonb, column groups, large values, 12,000-row
   transactions delivered in parts, large deletes, and unique logins claimed
   from a pool of 300, so nodes apart from each other take the same ones. Every
   few seconds a fault: a replicator killed (`kill -9`), a link cut or stalled
   or slowed, a node cut off from the others, a database's connections
   terminated, a PostgreSQL server crashed (an immediate stop, so WAL
   recovery), a column added node by node (a rolling deploy). The extended
   profile adds one long fault at a time: a node cut off for up to 45 minutes
   while both sides keep writing, all of them apart, a node down for up to an
   hour, a one-way cut, a flapping link, every node restarted at once, a node
   removed and another joined from a copy.
2. **Heal.** Faults stop, every link is restored, every node is up.
3. **Converge.** The test waits until every node has every other's
   transactions and nothing is held, within 600 s plus 20 ms per transaction
   a node lacks.
4. **Verify**, three independent ways:
   - **Pairwise comparison**: every pair of nodes compared with the
     consistency check (`Consistency.check!`, the same code as the Checks page
     and `vue_scaffold:replication:check`), and every row and version compared
     as well. Any difference fails the run.
   - **The ledger**: the test keeps its own record of every insert and delete
     the database acknowledged to the load. Every acknowledged insert must be
     on every node, and every acknowledged delete must hold everywhere. The
     two exceptions are writes a crashed database lost, and writes whose
     connection dropped before the reply came, which are "unsure". A write
     that is unsure may or may not have committed, so the ledger counts both
     outcomes as right. This catches what pairwise comparison can't: rows
     that are the same on every node because every node lost them.
   - **Alerts**: the others must have alerted about a node out of reach past
     the threshold, and once converged no alert may be left on.

A round that doesn't converge in time, a pair that differs, a ledger entry
that fails, or a write the load doesn't expect to be refused (a foreign-key
race, a deadlock, a node in the middle of a rejoin) fails the run at once.
`metrics.jsonl` records each node's log, database size, tombstones and
replicator memory every 5 minutes, to show slow growth that only a long run
would.

## The four runs

Each failed run found something, and each fix came with a test that fails
without it. None of the four found replication diverging; the first three
failures were in copies, wide tables and the test's own ledger.

| Run | Gem | Started | Outcome |
|---|---|---|---|
| 1 | 1f10795 | 2026-12-16 | failed at 67 h: a rejoin's copy outgrew the round's wait |
| 2 | 40d91da | 2026-12-19 | failed at round 71 (~46 h): b didn't converge in 600 s |
| 3 | 149f0db | 2026-12-21 | failed at round 20 (~10.7 h): the ledger's own bug |
| 4 | 8a1834d | 2026-12-21 23:47 CST | **passed**: 221 rounds, 5 days |

**Run 1.** All 417 pairwise checks passed. A rejoin copied 11.6 GB, because the
copy carried the whole change log (nothing is pruned before `keep`, 3 days),
and the restore outgrew the 15-minute wait at the end of a round. Fixed in
40d91da: copies leave out the history (`Replication.copy_skip_data`), and a
join clears the copied log and marks it pruned. The soak then restored with
`pg_restore -j 4 --exit-on-error` and allowed up to an hour for a rebuild
running at a round's end.

**Run 2.** Every pairwise check passed through round 70. Then b, after a copy,
couldn't catch up within 600 s. The soak's rolling-deploy fault added a column
every time and never dropped one, so `app.parents` had reached 556 extra
columns, and applying a change costs in proportion to the table's width.
Profiling showed it wasn't disks (3–15% busy) and wasn't the log's size (one-row
applies ran at the same speed on b's large database and a small one). Fixed in
149f0db: the soak caps the columns at 40 (real tables stay under 50), its batch
inserts turn into deletes once the table is full, and `vs_attnums` is looked up
once per change, not once per column.

A per-change `SET` list in `vs_update_row`, naming only the changed columns,
was measured and rejected: planning a new statement on every call cost more
than the fixed `CASE` saves, at every width up to 50 columns (49–51 µs against
18–40 at 10 columns, 67–70 against 39–50 at 50).

**Run 3.** Every pairwise check passed. The ledger flagged an acknowledged
insert missing on every node. d had deleted the row, committing 24 ms before
the soak crashed d's server, and the reply never reached the load. The writer
saw only a lost connection, so the ledger never recorded the delete. Replication
was right: a committed delete reached every node. Fixed in 8a1834d: a delete
whose connection drops puts its rows in the ledger's unsure set, and the batch
delete picks its rows first, so they're known.

## Run 4: the clean run

Gem 8a1834d, `SOAK=7200` (5 days), `SOAK_ROUND=30`, `SOAK_PROFILE=extended`,
`SOAK_CLUSTERS=1` (each node on a PostgreSQL server of its own),
`SOAK_SKEW=300000` (a's clock 5 minutes ahead, c's 5 minutes behind),
`SOAK_SEED=1505`. One 8-core machine with 20 GB of memory, every node and
proxy on it.

```
1 runs, 1 assertions, 0 failures, 0 errors, 0 skips
Finished in 432252.764515s
```

### Verified

- **221 rounds**, every one converged and verified.
- **1,035 pairwise checks, all ok**, with no row differing. A pair held 259,415
  rows at the first round and 1,485,146 at the last.
- **Ledger, every round**: every acknowledged insert on every node (140,240 at
  the end) and every acknowledged delete held (3,790,504). 2,287 writes were
  lost with a crashed database, and 1,404,669 were unsure; both were counted as
  right either way.
- **Alerts**: 228 alerts seen about a node out of reach, as expected, and the
  clock alert raised as expected in all 221 rounds (5 minutes of skew is past
  the threshold). None was left on after converging.

### Converging

After each round's faults stopped, the slowest node had every transaction in:

| | seconds |
|---|---|
| median | 32 |
| 90th percentile | 74 |
| slowest | 198 (round 128) |

The slowest round used 26% of its allowance (978 s). Rounds that ended right
after a long outage or a copy are the slow ones.

### What the nodes went through

| Fault | Count |
|---|---|
| writes | 14,472,227 |
| replicators killed (`kill -9`) | 11,900 |
| links cut | 10,455 |
| splits (a node cut off) | 7,859 |
| links stalled | 5,342 |
| slow links | 4,089 |
| servers crashed (WAL recovery) | 2,370 |
| databases restarted (connections terminated) | 2,310 |
| large transactions (12,000 rows) | 2,809 |
| large deletes | 1,873 |
| nodes down (long) | 74 |
| three-way splits | 68 |
| flapping links | 68 |
| one-way cuts | 58 |
| whole-cluster restarts | 58 |
| long splits, both sides writing | 51 |
| rolling deploys (a column node by node) | 40 |
| nodes added / removed | 29 / 28 |
| rejoins | 60 |

Claimed logins: 540,190 accounts made, 902,358 claims refused (the login was
taken; with a pool of 300 that's most of them).

Every count of something "refused" or "failed" in the summary is a fault doing
its job, not a fault in replication:

- **1,068 joins refused**: a node joining while a peer was out of reach is
  refused (a join needs every active node) and tries again.
- **24 copies failed**: a fault ended `pg_dump`'s or `pg_restore`'s connection
  during a rebuild; the copy was taken again.
- **94 claim errors**: a claim's call to a peer failed mid-call (a link cut,
  a server crashed); the save is refused and the load moves on.
- **4,719 foreign-key refusals (23503) and 762 deadlocks (40P01)**: what the
  load expects when it writes a child of a parent another node just deleted,
  and when its own concurrent writes collide. Each is logged and checked
  against the kinds the load expects.
- **86,682 writer reconnects**: the load's connection lost to a crash or a
  terminated connection.

### Growth over five days

| | at 11 h | at 5 days |
|---|---|---|
| replicator memory, per node | 116–157 MB | 102–158 MB |
| database size, per node | 0.7–1.5 GB | 2.0–2.9 GB |
| tombstones, per node | ~0.8 M | ~16.5 M |

- **Replicator memory is flat.** It rose for a moment after a copy or a long
  catch-up and settled back; the highest seen was 207 MB.
- **Database size is bounded.** It swings with the load (the table is held
  near 500,000 parents) and with copies, and the log is pruned every 10
  minutes once every node has it.
- **Tombstones grow without bound**, about 3.3 M a day here. That's expected
  today: pruning them isn't built yet (§9.4). The soak's delete rate is far
  beyond any real app's (it deleted 3.8 M rows that were kept deleted), so in
  production this is slow, but it's the one table that only grows. Building
  the tombstone prune of §9.4 is the open item this run points to. (Built
  since, 2026-12-28: a tombstone is dropped once every node has its delete and
  this node has everything each node wrote before it, older than the keep.)
- **The test process grew** to 5.1 GB, about 650 MB a day, while the
  replicators stayed flat. That's the ledger: an entry for every write,
  6.2 M at the end. It's the harness's cost, not the gem's.

## Running it again

```sh
LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libjemalloc.so.2 VS_REP_PREFIX=vs_s5d \
  SOAK_CLUSTERS=1 SOAK=7200 SOAK_ROUND=30 SOAK_PROFILE=extended \
  SOAK_SKEW=300000 SOAK_SEED=1505 bin/test test/replication/soak_test.rb
```

Run it from a worktree of its own (`git worktree add`), so the gem can change
meanwhile. Its logs go to `test/dummy/tmp/soak/<started>/`: `events.log` (every
fault and every round's verification), `metrics.jsonl`, each replicator's log,
and a file for each kind of refused write. Run 4's took 2.1 GB, most of it
the copies' dumps.

With the same seed, a run makes the same choices of faults and load, but the
timing is never the same: a failure is investigated from its logs, not
replayed.

### Pruning within a run

`SOAK_KEEP=<seconds>`, under the gem's 3-day floor, prunes during the run: the
log, the tombstones and dropped tables' rows, a pass every 2 minutes (the
floor is set aside in the test process only). Each round then reports the
tombstones left on each node and those dropped so far. The final run on gem
277f761 (`SOAK=180`, `SOAK_KEEP=3600`, `SOAK_SEED=2112`, otherwise as above)
passed 6 rounds: tombstones stayed between 110k and 256k a node while 535,787
were dropped, and its 109 cron slots each ran once. Two earlier short runs, with
a keep shorter than their outages, found what f920a6f and 277f761 fixed.
