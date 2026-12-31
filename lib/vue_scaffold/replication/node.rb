# A node's identity and lifecycle (§12): the first node of a cluster, a node
# made from a copy of a live node's database, a restored database stopped,
# confirmed or reset, a node removed, and pruning. `conn` is an Active Record
# connection or a Replication::Sql (a PG::Connection with the same methods).
module VueScaffold
  module Replication
    module Node
      module_function

      # system, timeline, and this database's own OID: a database re-created
      # from a dump on the same server has a new one (§12.3)
      IDENTITY = "(SELECT system_identifier FROM pg_control_system()), (SELECT timeline_id FROM pg_control_checkpoint()), " \
                 "(SELECT oid FROM pg_database WHERE datname = current_database())".freeze

      def state(conn)
        row = conn.select_rows("SELECT epoch, node, origin, state, reason FROM #{SCHEMA}.vs_state").first
        row && { epoch: row[0], node: row[1], origin: row[2].to_i, state: row[3], reason: row[4] }
      end

      # Catching up (§15): a node back from an outage holds less than its peers;
      # its health answers 503 meanwhile, so a load balancer keeps users away
      # until it's current. On above HIGH transactions behind the peers it
      # reached, off at LOW or fewer (no flapping on the lag of ordinary work).
      CATCH_UP_HIGH = 100
      CATCH_UP_LOW = 10
      CATCH_UP_FRESH = 120         # a peer counts if reached this recently (and since the replicator started)
      CATCH_UP_STARTING = 60       # a replicator just started, no peer reached yet: catching up this long at most
      CATCH_UP_ALERT = 15 * 60     # catching up this long: an alert
      CATCH_UP_MOST = 30 * 60      # then health answers 200 all the same (a node stuck behind still serves)

      # [peers reached, active peers, transactions behind]. Behind: what a
      # reached peer holds that this node lacks, counted only for a peer that
      # holds nearly all this node holds (lacking under a tenth as much of it).
      # So a node back from an outage is behind; after a split healed, two
      # sides that both wrote are behind neither (each lacks the other's: both
      # serve while they exchange, as during the split); a side that wrote far
      # less is. Peers out of reach don't count: a node cut off from all of
      # them serves its side.
      def lag(conn, since: nil)
        reach = "s.contacted_at > now() - interval '#{CATCH_UP_FRESH} seconds'"
        reach += " AND s.contacted_at >= '#{since.utc.strftime('%F %T.%6N')}+00'" if since
        reached, active, behind = conn.select_rows(<<~SQL).first
          WITH me AS (SELECT origin FROM #{SCHEMA}.vs_state),
          mine AS (  -- what this node holds of each origin, its own included
            SELECT origin, seq FROM #{SCHEMA}.vs_positions WHERE origin <> (SELECT origin FROM me)
            UNION ALL
            SELECT origin, coalesce((SELECT max(seq) FROM #{SCHEMA}.vs_transactions t WHERE t.origin = me.origin), 0) FROM me
          ), reachable AS (
            SELECT s.peer FROM #{SCHEMA}.vs_peer_status s JOIN #{SCHEMA}.vs_nodes n ON n.origin = s.peer AND n.state = 'active' WHERE #{reach}
          ), theirs AS (
            SELECT p.peer, p.origin, p.seq FROM #{SCHEMA}.vs_peer_positions p JOIN reachable r ON r.peer = p.peer
          ), ahead AS (   -- what each holds that this node lacks
            SELECT t.peer, sum(greatest(t.seq - coalesce(m.seq, 0), 0)) AS n FROM theirs t LEFT JOIN mine m ON m.origin = t.origin GROUP BY t.peer
          ), lacking AS ( -- what this node holds that each lacks
            SELECT r.peer, sum(greatest(m.seq - coalesce(t.seq, 0), 0)) AS n
            FROM reachable r CROSS JOIN mine m LEFT JOIN theirs t ON t.peer = r.peer AND t.origin = m.origin GROUP BY r.peer
          )
          SELECT (SELECT count(*) FROM reachable),
                 (SELECT count(*) FROM #{SCHEMA}.vs_nodes WHERE state = 'active' AND origin <> (SELECT origin FROM me)),
                 coalesce(max(a.n) FILTER (WHERE coalesce(l.n, 0) * 10 < a.n), 0)
          FROM ahead a LEFT JOIN lacking l ON l.peer = a.peer
        SQL
        [ reached.to_i, active.to_i, behind.to_i ]
      end

      # The replicator's turn: this node's lag recorded, catching up turned on
      # or off. started_at: when the replicator started (first: true on its
      # first turn). Starting, it's catching up until it has heard from every
      # peer, CATCH_UP_STARTING at most: an app up before then would answer
      # 200 at once, or compare itself with a peer no further ahead.
      # Returns [catching up?, transactions behind or nil].
      def catch_up!(conn, started_at:, first: false, high: CATCH_UP_HIGH, low: CATCH_UP_LOW, now: Time.now)
        reached, active, behind = lag(conn, since: started_at)
        set = if reached < active && now - started_at < CATCH_UP_STARTING
                "behind = NULL, catching_up_since = #{first ? 'now()' : 'coalesce(catching_up_since, now())'}"
              elsif behind > high then "behind = #{behind}, catching_up_since = #{first ? 'now()' : 'coalesce(catching_up_since, now())'}"
              elsif behind <= low then "behind = #{behind}, catching_up_since = NULL"
              else "behind = #{behind}#{', catching_up_since = now()' if first}"
              end
        row = conn.select_rows("UPDATE #{SCHEMA}.vs_state SET #{set}, behind_at = now() RETURNING catching_up_since IS NOT NULL, behind").first
        [ [ true, 't', 'true' ].include?(row[0]), row[1]&.to_i ]
      end

      # {since:, behind:, serving:} while this node is catching up, else nil.
      # serving: past CATCH_UP_MOST, answering 200 all the same. A replicator
      # that hasn't looked lately (stopped) isn't taken for catching up.
      def catching_up(conn)
        since, behind, fresh, over = conn.select_rows(<<~SQL).first
          SELECT catching_up_since, behind, behind_at > now() - interval '#{CATCH_UP_FRESH} seconds',
                 catching_up_since < now() - interval '#{CATCH_UP_MOST} seconds'
          FROM #{SCHEMA}.vs_state
        SQL
        return nil unless since && [ true, 't', 'true' ].include?(fresh)
        { since: Time.parse(since.to_s), behind: behind&.to_i, serving: [ true, 't', 'true' ].include?(over) }
      end

      # The other active nodes: [origin, node, conninfo].
      def peers(conn)
        me = state(conn) or return []
        conn.select_rows("SELECT origin, node, conninfo FROM #{SCHEMA}.vs_nodes WHERE origin <> #{me[:origin]} AND state = 'active' ORDER BY origin")
            .map { |origin, node, info| [ origin.to_i, node, info ] }
      end

      # The first node: a new epoch, origin 1 (§12.1).
      def init!(conn, node:, conninfo: nil)
        raise ArgumentError, "already a node (#{state(conn)[:node]})" if state(conn)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_state (epoch, node, origin, state, system_identifier, timeline, db_oid)
            VALUES (gen_random_uuid(), #{conn.quote(node)}, 1, 'active', #{IDENTITY});
          INSERT INTO #{SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (1, #{conn.quote(node)}, #{conn.quote(conninfo)});
        SQL
        state(conn)
      end

      # Turns a copy of a live node's database into a node (§12.2): checks the
      # copy's age against keep, takes a new origin from the seed (which
      # records the membership; every node learns it by replication), and sets
      # the positions from the copy. `seed`: a connection to a live node.
      # Used for a new node and, under the node's own name, to rejoin (§12.3).
      CONFIRM = 300 # seconds a join waits for its registration to reach every node

      # Turns a copy of a live node's database into node `node`, registered
      # through seed (§12.2). Membership must be the same on every active
      # node, each reachable, before it registers, and its registration on
      # every one after (no other node given its origin meanwhile): joins are
      # one at a time by agreement, not by the operator's care.
      # connect: conninfo -> Sql, to reach the other nodes (default: as vs_peer,
      # over the mesh); false: no agreement (a cluster's first join, tests).
      # poll: called while waiting for the registration to spread.
      # wait: seconds to keep trying while a node can't be reached or the
      # membership isn't the same everywhere yet (nodes restarting, a join on
      # its way), every retry_every seconds, saying why to on_wait.
      def join!(conn, node:, seed:, conninfo: nil, keep_seconds: nil, connect: nil, confirm: CONFIRM, poll: nil,
                wait: 0, retry_every: 10, on_wait: nil)
        Replication.check_keep!(keep_seconds, 'join')
        source = state(conn) or raise ArgumentError, 'not a copy of a node (no vs_state)'
        # the copy's column maps renumbered for this database now, before any
        # schema change here compares with them (§13)
        Attach.rebase_all_columns!(conn)
        # young enough when the join completes, not only when it starts (it
        # may wait, then confirm): what the copy lacks must still be in the
        # logs until every node knows this one (found by the soak test: a
        # copy aged past keep while its join waited, and nothing held what
        # it lacked any more)
        fresh = lambda do
          return unless keep_seconds
          age = conn.select_value("SELECT extract(epoch FROM now() - max(at)) FROM #{SCHEMA}.vs_transactions").to_f
          return if age + (connect == false ? 0 : confirm) <= keep_seconds
          raise ArgumentError, "the copy is #{duration(age)} old: too old to join with keep at #{duration(keep_seconds)} " \
                               "#{connect == false ? '' : "(and #{duration(confirm)} to confirm) "}" \
                               'changes made since may be gone from the logs; take a new copy (or raise keep first)'
        end
        fresh.call
        hello = JSON.parse(seed.exec_params("SELECT #{SCHEMA}.vs_hello($1::uuid, 0::smallint, NULL)", [ source[:epoch] ]).getvalue(0, 0))
        raise Refused.new(hello['status'], "the seed refused: #{hello['status']}") unless hello['status'] == 'active'
        connect = ->(info) { Sql.peer(info, Replication.settings&.peer_credentials) } if connect.nil?
        give_up = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
        begin
          fresh.call
          agreement!(seed, node, connect) if connect
          origin = seed.exec_params("SELECT #{SCHEMA}.vs_register($1, $2)", [ node, conninfo ]).getvalue(0, 0).to_i
          confirm_join!(seed, node, origin, connect, confirm, poll) if connect
        rescue Refused => e
          raise unless %w[membership origin_conflict].include?(e.status) &&
                       Process.clock_gettime(Process::CLOCK_MONOTONIC) + retry_every <= give_up
          on_wait&.call(e.message)
          sleep retry_every
          retry
        end
        head = conn.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{source[:origin]}")
        conn.execute(<<~SQL)
          BEGIN;
          SET LOCAL vs.capture = 'off';
          UPDATE #{SCHEMA}.vs_state SET node = #{conn.quote(node)}, origin = #{origin}, state = 'active', reason = NULL,
            (system_identifier, timeline, db_oid) = (#{IDENTITY});
          #{head ? "INSERT INTO #{SCHEMA}.vs_positions (origin, seq) VALUES (#{source[:origin]}, #{head.to_i}) ON CONFLICT (origin) DO UPDATE SET seq = EXCLUDED.seq;" : ''}
          DELETE FROM #{SCHEMA}.vs_peer_positions;
          -- the copy's history (§12.2): its rows are in the data, and what
          -- another node lacks is in the logs of the nodes that have it. So
          -- the log is cleared, whether the copy brought it (a whole copy) or
          -- only its transactions (COPY_SKIP_DATA), and marked pruned up to
          -- where the copy stands: never relayed from here (§7.6). What
          -- reached the copy isn't news for the app's hooks (§9.8)
          INSERT INTO #{SCHEMA}.vs_pruned (origin, seq) SELECT origin, seq FROM #{SCHEMA}.vs_positions
            ON CONFLICT (origin) DO UPDATE SET seq = greatest(#{SCHEMA}.vs_pruned.seq, EXCLUDED.seq);
          TRUNCATE #{SCHEMA}.vs_changes, #{SCHEMA}.vs_transactions;
          DELETE FROM #{SCHEMA}.vs_hook_positions;
          -- the source's own records, if the copy brought them
          DELETE FROM #{SCHEMA}.vs_conflicts;
          DELETE FROM #{SCHEMA}.vs_checks;
          DELETE FROM #{SCHEMA}.vs_alerts;
          DELETE FROM #{SCHEMA}.vs_refusals;
          DELETE FROM #{SCHEMA}.vs_clock_log;
          DELETE FROM #{SCHEMA}.vs_clock_events;
          DELETE FROM #{SCHEMA}.vs_peer_status;
          -- this origin's transactions numbered from 1 (the copy's counter is
          -- its source's): gapless, so a count of what a peer lacks is exact (§15)
          SELECT setval('#{SCHEMA}.vs_seq', 1, false);
          COMMIT;
        SQL
        # rejoining: what the lost database was running is the cluster's again
        Jobs.release_node!(conn, node)
        # the copied node's local job queue isn't this one's (§12.2)
        cleared = Jobs.clear_backend!(conn)
        state(conn).merge(cleared_jobs: cleared)
      end

      def duration(seconds)
        seconds = seconds.to_f
        if seconds >= 7200 then "#{(seconds / 3600).round(1)} h"
        elsif seconds >= 120 then "#{(seconds / 60).round} min"
        else "#{seconds.round} s"
        end
      end

      # {"me" => origin, "nodes" => [[id, origin, node, state, conninfo]]}
      def membership(sql) = JSON.parse(sql.select_value("SELECT #{SCHEMA}.vs_membership()"))

      # The nodes a join must reach: the seed's active members, but the seed
      # and the node joining (its old origin's database is the copy).
      def join_peers(view, node) = view['nodes'].select { |_, origin, name, st, _| st == 'active' && name != node && origin != view['me'] }

      # Each active node's membership, as [name, view] (the seed's first);
      # raises when one can't be reached.
      def views(seed, node, connect)
        seen = membership(seed)
        [ [ 'the seed', seen ] ] + join_peers(seen, node).map do |_, _, name, _, info|
          peer = connect.call(info)
          view = membership(peer)
          # (its address answered by a copy not joined yet: that node is being
          # replaced, as good as out of reach)
          raise Refused.new('membership', "#{name} is being replaced (a copy not joined yet): wait for it, or remove it if it is gone for good") if view['copy']
          [ name, view ]
        rescue PG::Error => e
          raise Refused.new('membership', "#{name} can't be reached (#{e.message.lines.first.to_s.strip}): a join needs every active node; " \
                                          'wait for it, or remove it if it is gone for good')
        ensure
          peer&.close
        end
      end

      # Before registering: every active node holds the same membership.
      def agreement!(seed, node, connect)
        rows = views(seed, node, connect).map { |name, view| [ name, view['nodes'].map { |id, origin, n, st, _| [ id, origin, n, st ] } ] }
        return if rows.map(&:last).uniq.size == 1
        apart = rows.reject { |_, r| r == rows.first.last }.map(&:first)
        raise Refused.new('membership', "membership isn't the same on every node yet (#{apart.join(', ')} differ from the seed: " \
                                        'a join or removal still on its way): try again in a minute')
      end

      # After registering: the registration on every node, and no other node
      # given the same origin (a join through another seed at the same
      # moment: the origin is unique, so the later registration of the two is
      # settled away, first wins, §11.2). A node out of reach meanwhile (the
      # seed too) is asked again until `seconds` pass; then, or on a clash,
      # the registration is withdrawn and the join refused: the copy isn't
      # made the node, and joining again later is safe.
      def confirm_join!(seed, node, origin, connect, seconds, poll)
        mine = membership(seed)['nodes'].find { |_, o, n, st, _| o == origin && n == node && st == 'active' }&.first
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        withdraw = lambda do |status, message|
          begin
            seed.exec_params("SELECT #{SCHEMA}.vs_unregister($1::uuid)", [ mine ]) if mine
          rescue PG::Error
            nil # (the seed out of reach: a join again marks it gone, §12.2)
          end
          raise Refused.new(status, message)
        end
        withdraw.call('origin_conflict', "origin #{origin} was settled to another node at once: try again") unless mine
        loop do
          views = begin
            views(seed, node, connect)
          rescue Refused, PG::Error
            nil # (one out of reach for a moment: asked again)
          end
          if views
            # settled away at the seed: the other registration came first (a
            # node still holding the other only hasn't had the settle yet)
            withdraw.call('origin_conflict', "another node was given origin #{origin} first (a join at the same moment): try again") if views.first.last['nodes'].none? { |id, *| id == mine }
            return if views.all? { |_, v| v['nodes'].any? { |id, *| id == mine } }
          end
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            withdraw.call('membership', "the registration didn't reach every node within #{seconds}s (one out of reach?): withdrawn; try again")
          end
          poll ? poll.call : sleep(2)
        end
      end

      # Stops writes when this isn't the database the node was made in (§12.3);
      # returns the state.
      def check!(conn) = conn.select_value("SELECT #{SCHEMA}.vs_check_identity()")

      def stop!(conn, reason)
        conn.execute("UPDATE #{SCHEMA}.vs_state SET state = 'stopped', reason = #{conn.quote(reason)} WHERE state = 'active'")
      end

      # The operator's word that a moved database lost nothing (§12.3).
      def confirm!(conn)
        conn.execute("UPDATE #{SCHEMA}.vs_state SET state = 'active', reason = NULL, (system_identifier, timeline, db_oid) = (#{IDENTITY})")
        state(conn)
      end

      # Every node lost: this database (restored from a backup) starts a new
      # epoch alone (§12.4); the others are copied from it and rejoin.
      def reset!(conn)
        me = state(conn) or raise ArgumentError, 'not a node'
        conn.execute(<<~SQL)
          BEGIN;
          SET LOCAL vs.capture = 'off';
          DELETE FROM #{SCHEMA}.vs_changes;
          DELETE FROM #{SCHEMA}.vs_transactions;
          DELETE FROM #{SCHEMA}.vs_positions;
          DELETE FROM #{SCHEMA}.vs_peer_positions;
          DELETE FROM #{SCHEMA}.vs_pruned;
          DELETE FROM #{SCHEMA}.vs_held;
          DELETE FROM #{SCHEMA}.vs_staged;
          DELETE FROM #{SCHEMA}.vs_staging;
          DELETE FROM #{SCHEMA}.vs_nodes WHERE origin <> #{me[:origin]};
          UPDATE #{SCHEMA}.vs_state SET epoch = gen_random_uuid(), state = 'active', reason = NULL, (system_identifier, timeline, db_oid) = (#{IDENTITY});
          COMMIT;
        SQL
        state(conn)
      end

      # Before removing a node that's still reachable (§12.6): waits until
      # every other active node holds all of its transactions (its head, by its
      # own account), each asked with vs_hello as a peer would (this node's own
      # positions read here). Writes on it must have stopped first (traffic
      # routed away): what it commits later isn't waited for. Raises Refused
      # after `wait` seconds, saying who lacks what (or can't be reached);
      # on_wait hears it every poll meanwhile.
      def drain!(conn, node, connect: nil, wait: CONFIRM, poll: 5, on_wait: nil)
        me = state(conn) or raise ArgumentError, 'not a node'
        nodes = conn.select_rows("SELECT origin, node, conninfo FROM #{SCHEMA}.vs_nodes WHERE state = 'active' ORDER BY origin")
        target = nodes.find { |_, name, _| name == node } or raise ArgumentError, "no active node #{node}"
        origin, _, info = target
        origin = origin.to_i
        connect = ->(i) { Sql.peer(i, Replication.settings&.peer_credentials) } if connect.nil?
        ask = lambda do |o, i| # [head of `origin` it holds, its own head]
          if o.to_i == me[:origin]
            [ conn.select_value("SELECT seq FROM #{SCHEMA}.vs_positions WHERE origin = #{origin}").to_i,
              conn.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{me[:origin]}").to_i ]
          else
            peer = connect.call(i)
            hello = JSON.parse(peer.exec_params("SELECT #{SCHEMA}.vs_hello($1::uuid, 0::smallint, NULL)", [ me[:epoch] ]).getvalue(0, 0))
            raise Refused.new(hello['status'], "#{hello['status']}") unless hello['status'] == 'active'
            [ hello.dig('positions', origin.to_s).to_i, hello['head'].to_i ]
          end
        ensure
          peer&.close
        end
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
        loop do
          lacking = begin
            head = ask.call(origin, info).last
            nodes.reject { |o, _, _| o.to_i == origin }.filter_map do |o, name, i|
              held = ask.call(o, i).first
              "#{name} lacks #{head - held}" if held < head
            rescue PG::Error, Refused => e
              "#{name} can't be reached (#{e.message.lines.first.to_s.strip})"
            end
          rescue PG::Error, Refused => e
            [ "#{node} can't be reached (#{e.message.lines.first.to_s.strip}): remove it without draining if it's gone for good" ]
          end
          return true if lacking.empty?
          message = "#{node} not drained: #{lacking.join('; ')}"
          raise Refused.new('draining', "#{message} (after #{duration(wait)})") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          on_wait&.call(message)
          sleep poll
        end
      end

      # A large transaction staged here in part (§7.4) whose origin is gone
      # (its database lost, or removed) and that no active node is known to
      # hold: its other parts can never come. Dropped, with its staged
      # changes: an all-or-nothing one applied nothing (it's lost with its
      # origin's database, as its later transactions are); a splittable one's
      # applied parts stay, as from a split. If a node holds it after all
      # (what's known of its positions out of date), it is sent again whole,
      # from its first part. Under the apply lock: never while a part
      # arrives. Returns the transactions dropped. (Found by the soak test: a
      # rejoined node's database lost again mid-delivery left one staged on a
      # peer for good, and the cluster never converged.)
      def drop_unfinishable!(conn)
        conn.transaction do
          conn.execute("SELECT pg_advisory_xact_lock(#{Schema::APPLY_LOCK})")
          conn.select_value(<<~SQL).to_i
            WITH doomed AS (
              DELETE FROM #{SCHEMA}.vs_staging s
              WHERE EXISTS (SELECT 1 FROM #{SCHEMA}.vs_nodes n WHERE n.origin = s.origin AND n.state = 'gone')
                AND NOT EXISTS (
                  SELECT 1 FROM #{SCHEMA}.vs_peer_positions p
                  JOIN #{SCHEMA}.vs_nodes n ON n.origin = p.peer AND n.state = 'active'
                  WHERE p.origin = s.origin AND p.seq >= s.seq)
              RETURNING s.origin, s.seq
            ), staged AS (
              DELETE FROM #{SCHEMA}.vs_staged x USING doomed d WHERE x.origin = d.origin AND x.seq = d.seq
            )
            SELECT count(*) FROM doomed
          SQL
        end
      end

      # A node leaves for good (§12.6): gone everywhere (the change replicates);
      # it no longer holds back pruning, and its calls are refused.
      def remove!(conn, node)
        conn.execute("UPDATE #{SCHEMA}.vs_nodes SET state = 'gone' WHERE node = #{conn.quote(node)} AND state <> 'gone'")
      end

      # Deletes what every active node has and is older than keep (§7.6), and
      # finished replicated jobs older than keep (done, failed, and skipped
      # cron slots: each node its own, by the same rule, capture off; kept
      # that long so a stale copy still on its way, a split node's, meets the
      # newer row and loses, instead of coming back as a job to run). Returns
      # the transactions deleted.
      def prune!(conn, keep_seconds:)
        return 0 unless state(conn)
        conn.execute(<<~SQL)
          BEGIN;
          SET LOCAL vs.capture = 'off';
          DELETE FROM #{SCHEMA}.vs_jobs WHERE state IN ('done', 'failed', 'skipped') AND finished_at < now() - interval '#{keep_seconds.to_i} seconds';
          -- a job's change waiting here longer than the keep for a row this
          -- node no longer has: pruned here, finished (each node prunes its
          -- own, unlogged); its row is never coming, the change never applies
          -- (found by the soak with a short keep: a node back from longer
          -- away skipped a cron slot the others had run and pruned; held for
          -- good, the nodes never converged)
          DELETE FROM #{SCHEMA}.vs_held h WHERE h.tbl = '#{Schema::JOBS}' AND h.created_at < now() - interval '#{keep_seconds.to_i} seconds'
            AND NOT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_jobs j WHERE j.id = h.id);
          COMMIT;
        SQL
        peers = peers(conn).map(&:first)
        limits = conn.select_rows("SELECT DISTINCT origin FROM #{SCHEMA}.vs_transactions").to_h do |(origin)|
          origin = origin.to_i
          upto = peers.reject { |peer| peer == origin }.map do |peer|
            conn.select_value("SELECT seq FROM #{SCHEMA}.vs_peer_positions WHERE peer = #{peer} AND origin = #{origin}").to_i
          end.min
          [ origin, upto ] # nil: no other node needs it (a cluster of one, or only its origin left)
        end
        limits.sum do |origin, upto|
          bound = upto ? "AND seq <= #{upto}" : ''
          conn.select_value(<<~SQL).to_i
            WITH gone AS (
              DELETE FROM #{SCHEMA}.vs_transactions
              WHERE origin = #{origin} #{bound} AND at < now() - interval '#{keep_seconds.to_i} seconds'
                -- each origin's latest stays: it's how far that origin got (vs_hello's head, §12.3)
                AND seq < (SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{origin})
              RETURNING origin, xid, seq
            ), changes AS (
              DELETE FROM #{SCHEMA}.vs_changes c USING gone WHERE c.origin = gone.origin AND c.xid = gone.xid
            ), horizon AS (
              -- the log now holds only what's after this (the sender's check)
              INSERT INTO #{SCHEMA}.vs_pruned (origin, seq) SELECT #{origin}, max(seq) FROM gone HAVING count(*) > 0
                ON CONFLICT (origin) DO UPDATE SET seq = greatest(#{SCHEMA}.vs_pruned.seq, EXCLUDED.seq)
            )
            SELECT count(*) FROM gone
          SQL
        end
      end

      # Tombstones no change can still need (§9.4), each pass a step further:
      # 1. rows from before this was built (no transaction known): their
      #    delete looked up in the log once; no longer there, the log was
      #    pruned past it, which needs every node to have had it: acknowledged;
      # 2. acknowledged: every active node holds the transaction it was
      #    written in (its own origin's head counts for its own);
      # 3. fenced: each active node's head as recorded after that (a hello
      #    since: at least once a minute), so whatever a node wrote before it
      #    had the delete is at or below it;
      # 4. dropped: this node holds every node's changes up to its fence, and
      #    it's older than the log's keep. A late update or a stale insert of
      #    the deleted life then can't still be on its way (dropped too soon,
      #    an insert would bring the row back on this node alone).
      # Membership changed since a fence (a node added or gone): fenced again.
      # Returns how many were dropped.
      def prune_tombstones!(conn, keep_seconds:)
        me = state(conn) or return 0
        s = SCHEMA
        active = "SELECT origin FROM #{s}.vs_nodes WHERE state = 'active' AND origin <> #{me[:origin].to_i}"
        # 1. from before: their transaction in the log, or acknowledged (pruned from it)
        legacy = conn.select_value("SELECT EXISTS (SELECT 1 FROM #{s}.vs_tombstones WHERE xid IS NULL AND seq IS NULL)")
        conn.execute(<<~SQL) if [ true, 't', 'true' ].include?(legacy)
          UPDATE #{s}.vs_tombstones t SET seq_origin = d.origin, seq = d.seq, at = now(), xid = '0'::xid8
          FROM (SELECT DISTINCT ON (c.tbl, c.id, c.v) c.tbl, c.id, c.v, tx.origin, tx.seq
                FROM #{s}.vs_changes c JOIN #{s}.vs_transactions tx ON tx.origin = c.origin AND tx.xid = c.xid
                WHERE c.op = 'D' AND tx.seq IS NOT NULL ORDER BY c.tbl, c.id, c.v, tx.seq) d
          WHERE t.xid IS NULL AND t.seq IS NULL AND d.tbl = t.tbl AND d.id = t.id AND d.v = t.v;
          UPDATE #{s}.vs_tombstones SET at = now(), xid = '0'::xid8, acked_at = now() WHERE xid IS NULL AND seq IS NULL;
        SQL
        # membership changed since a fence: again
        conn.execute(<<~SQL)
          UPDATE #{s}.vs_tombstones t SET acked_at = NULL, fence = NULL
          WHERE t.fence IS NOT NULL AND t.seq IS NOT NULL
            AND (SELECT array_agg(k::int ORDER BY k::int) FROM jsonb_object_keys(t.fence) k) IS DISTINCT FROM (SELECT array_agg(origin::int ORDER BY origin) FROM (#{active}) a)
        SQL
        # 2. every active node holds the transaction it was written in
        conn.execute(<<~SQL)
          UPDATE #{s}.vs_tombstones t SET acked_at = now()
          WHERE t.acked_at IS NULL AND t.seq IS NOT NULL
            AND NOT EXISTS (
              SELECT 1 FROM (#{active}) n
              WHERE coalesce((SELECT p.seq FROM #{s}.vs_peer_positions p WHERE p.peer = n.origin AND p.origin = t.seq_origin), 0) < t.seq)
        SQL
        # 3. each active node's head, recorded after every acknowledgement it covers
        heads = conn.select_rows(<<~SQL)
          SELECT n.origin, p.seq, p.updated_at FROM (#{active}) n
          LEFT JOIN #{s}.vs_peer_positions p ON p.peer = n.origin AND p.origin = n.origin
        SQL
        if heads.empty?
          conn.execute("UPDATE #{s}.vs_tombstones SET fence = '{}' WHERE acked_at IS NOT NULL AND fence IS NULL") # (a cluster of one)
        elsif heads.none? { |_, seq, _| seq.nil? }
          fence = JSON.generate(heads.to_h { |origin, seq, _| [ origin.to_s, seq.to_i ] })
          oldest = heads.map(&:last).min
          conn.execute("UPDATE #{s}.vs_tombstones SET fence = #{conn.quote(fence)}::jsonb WHERE acked_at IS NOT NULL AND fence IS NULL AND acked_at < #{conn.quote(oldest)}::timestamptz")
        end
        # 4. every node's changes up to its fence here, and older than the keep
        conn.select_value(<<~SQL).to_i
          WITH gone AS (
            DELETE FROM #{s}.vs_tombstones t
            WHERE t.fence IS NOT NULL AND t.at < now() - interval '#{keep_seconds.to_i} seconds'
              AND NOT EXISTS (
                SELECT 1 FROM jsonb_each_text(t.fence) f
                WHERE coalesce((SELECT p.seq FROM #{s}.vs_positions p WHERE p.origin = f.key::smallint), 0) < f.value::bigint)
            RETURNING 1
          )
          SELECT count(*) FROM gone
        SQL
      end

      # Dropped tables' rows (§13), once nothing here names their number: the
      # table gone, its tombstones and its held changes (no row of it can come
      # back: a change for a table this node lacks pauses until its sender
      # drops it too, and is then left out; a change held for its row, the
      # row's insert left out by a sender that dropped the table first, waited
      # for good: found by the soak, a node never converged), and its log pruned (the log keeps it the keep, for
      # nodes catching up; the sender leaves its changes out). Its trigger
      # functions go with it; its number is never given again
      # (vs_state.last_table_num). Peers name tables, not numbers: a peer
      # still holding its row is no matter. Returns how many.
      def prune_tables!(conn)
        return 0 unless state(conn)
        s = SCHEMA
        gone = conn.select_rows("SELECT num, name FROM #{s}.vs_tables WHERE to_regclass(name) IS NULL ORDER BY num")
        gone.count do |row|
          num = row[0].to_i
          conn.execute("DELETE FROM #{s}.vs_tombstones WHERE tbl = #{num}")
          conn.execute("DELETE FROM #{s}.vs_held WHERE tbl = #{conn.quote(row[1])}")
          next false if [ true, 't', 'true' ].include?(conn.select_value("SELECT EXISTS (SELECT 1 FROM #{s}.vs_changes WHERE tbl = #{num})"))
          conn.execute(<<~SQL)
            UPDATE #{s}.vs_state SET last_table_num = greatest(coalesce(last_table_num, 0), #{num});
            DELETE FROM #{s}.vs_tables WHERE num = #{num};
            DROP FUNCTION IF EXISTS #{s}.vs_capture_#{num}();
            DROP FUNCTION IF EXISTS #{s}.vs_log_#{num}()
          SQL
          true
        end
      end

      # Records a peer by hand (tests; membership normally replicates).
      def add_peer!(conn, origin:, node:, conninfo:)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (#{origin.to_i}, #{conn.quote(node)}, #{conn.quote(conninfo)})
            ON CONFLICT (origin) DO UPDATE SET node = EXCLUDED.node, conninfo = EXCLUDED.conninfo, state = 'active'
        SQL
      end
    end
  end
end
