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
      def join!(conn, node:, seed:, conninfo: nil, keep_seconds: nil)
        source = state(conn) or raise ArgumentError, 'not a copy of a node (no vs_state)'
        if keep_seconds
          age = conn.select_value("SELECT extract(epoch FROM now() - max(at)) FROM #{SCHEMA}.vs_transactions").to_f
          if age > keep_seconds
            raise ArgumentError, "the copy is #{(age / 3600).round(1)} h old, older than keep (#{(keep_seconds / 3600.0).round(1)} h): " \
                                 'changes made since may be gone from the logs; take a new copy (or raise keep first)'
          end
        end
        hello = JSON.parse(seed.exec_params("SELECT #{SCHEMA}.vs_hello($1::uuid, 0::smallint, NULL)", [ source[:epoch] ]).getvalue(0, 0))
        raise Refused.new(hello['status'], "the seed refused: #{hello['status']}") unless hello['status'] == 'active'
        origin = seed.exec_params("SELECT #{SCHEMA}.vs_register($1, $2)", [ node, conninfo ]).getvalue(0, 0).to_i
        head = conn.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{source[:origin]}")
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_state SET node = #{conn.quote(node)}, origin = #{origin}, state = 'active', reason = NULL,
            (system_identifier, timeline, db_oid) = (#{IDENTITY});
          #{head ? "INSERT INTO #{SCHEMA}.vs_positions (origin, seq) VALUES (#{source[:origin]}, #{head.to_i}) ON CONFLICT (origin) DO UPDATE SET seq = EXCLUDED.seq;" : ''}
          DELETE FROM #{SCHEMA}.vs_peer_positions;
        SQL
        state(conn)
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
          DELETE FROM #{SCHEMA}.vs_held;
          DELETE FROM #{SCHEMA}.vs_staged;
          DELETE FROM #{SCHEMA}.vs_staging;
          DELETE FROM #{SCHEMA}.vs_nodes WHERE origin <> #{me[:origin]};
          UPDATE #{SCHEMA}.vs_state SET epoch = gen_random_uuid(), state = 'active', reason = NULL, (system_identifier, timeline, db_oid) = (#{IDENTITY});
          COMMIT;
        SQL
        state(conn)
      end

      # A node leaves for good (§12.6): gone everywhere (the change replicates);
      # it no longer holds back pruning, and its calls are refused.
      def remove!(conn, node)
        conn.execute("UPDATE #{SCHEMA}.vs_nodes SET state = 'gone' WHERE node = #{conn.quote(node)} AND state <> 'gone'")
      end

      # Deletes what every active node has and is older than keep (§7.6), and
      # finished replicated jobs older than keep (each node its own, by the same
      # rule: capture off). Returns the transactions deleted.
      def prune!(conn, keep_seconds:)
        return 0 unless state(conn)
        conn.execute(<<~SQL)
          BEGIN;
          SET LOCAL vs.capture = 'off';
          DELETE FROM #{SCHEMA}.vs_jobs WHERE state IN ('done', 'failed') AND finished_at < now() - interval '#{keep_seconds.to_i} seconds';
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
              RETURNING origin, xid
            ), changes AS (
              DELETE FROM #{SCHEMA}.vs_changes c USING gone WHERE c.origin = gone.origin AND c.xid = gone.xid
            )
            SELECT count(*) FROM gone
          SQL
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
