# A node's identity and lifecycle (§12): the first node of a cluster, and a
# node made from a copy of a live node's database. `conn` is an Active Record
# connection or anything answering select_value / select_rows / execute /
# quote (Replication::Sql wraps a PG::Connection).
module VueScaffold
  module Replication
    module Node
      module_function

      def state(conn)
        row = conn.select_rows("SELECT epoch, node, origin, state, reason FROM #{SCHEMA}.vs_state").first
        row && { epoch: row[0], node: row[1], origin: row[2].to_i, state: row[3], reason: row[4] }
      end

      # The first node: a new epoch, origin 1 (§12.1).
      def init!(conn, node:, conninfo: nil)
        raise ArgumentError, "already a node (#{state(conn)[:node]})" if state(conn)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_state (epoch, node, origin, state) VALUES (gen_random_uuid(), #{conn.quote(node)}, 1, 'active');
          INSERT INTO #{SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (1, #{conn.quote(node)}, #{conn.quote(conninfo)});
        SQL
        state(conn)
      end

      # Turns a copy of a live node's database into a new node (§12.2): a new
      # origin (from the seed), positions from the copy, the source's own
      # bookkeeping cleared. `seed` is a PG::Connection to a live node.
      def join!(conn, node:, seed:, conninfo: nil)
        source = state(conn) or raise ArgumentError, 'not a copy of a node (no vs_state)'
        hello = JSON.parse(seed.exec_params("SELECT #{SCHEMA}.vs_hello($1::uuid, 0::smallint)", [ source[:epoch] ]).getvalue(0, 0))
        raise Refused.new(hello['status'], "the seed refused: #{hello['status']}") unless hello['status'] == 'active'
        origin = seed.exec_params("SELECT #{SCHEMA}.vs_register($1, $2)", [ node, conninfo ]).getvalue(0, 0).to_i
        head = conn.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{source[:origin]}")
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_state SET node = #{conn.quote(node)}, origin = #{origin}, state = 'active', reason = NULL;
          #{head ? "INSERT INTO #{SCHEMA}.vs_positions (origin, seq) VALUES (#{source[:origin]}, #{head.to_i}) ON CONFLICT (origin) DO UPDATE SET seq = EXCLUDED.seq;" : ''}
          DELETE FROM #{SCHEMA}.vs_peer_positions;
          INSERT INTO #{SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (#{origin}, #{conn.quote(node)}, #{conn.quote(conninfo)})
            ON CONFLICT (origin) DO UPDATE SET node = EXCLUDED.node, conninfo = EXCLUDED.conninfo, state = 'active';
        SQL
        state(conn)
      end

      # Records a peer in this node's membership (phase 1: by hand; §3.1's
      # replicated membership comes later).
      def add_peer!(conn, origin:, node:, conninfo:)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_nodes (origin, node, conninfo) VALUES (#{origin.to_i}, #{conn.quote(node)}, #{conn.quote(conninfo)})
            ON CONFLICT (origin) DO UPDATE SET node = EXCLUDED.node, conninfo = EXCLUDED.conninfo, state = 'active'
        SQL
      end
    end
  end
end
