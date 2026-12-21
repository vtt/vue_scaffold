# The witness (docs/design/replication-routing.md §10): a member that only
# votes, so a cluster of two data nodes (or four) has an odd number of votes
# and one side of a split still holds a majority for on_primary blocks.
#
# No program of its own: a small PostgreSQL on the mesh, with one row
# (admin.vs_witness, its vote) and one function, vs_witness_vote. Each data
# node's replicator asks it every few seconds for its own vote's primary:
# granted (and renewed) when the witness backs that primary already, or when
# its vote has gone unrenewed for a lease; refused otherwise, answering the
# primary it backs. Read like any vote (§5.2): the asker counts it until the
# moment it asked plus the lease; the witness keeps it at least a lease after
# its last renewal, on its own clock.
#
# In membership (vs_nodes) it has state 'witness': counted for majorities
# only; never a candidate, never sent changes, never in priority.
#
#   bin/rails vue_scaffold:replication:witness NAME=w1 ADDRESS=10.77.0.9[:port][/database]
#
# installs it there (ADMIN: a conninfo allowed to create the schema and the
# peer role; by default this app's database user and password) and records it
# in membership, from any node.
module VueScaffold
  module Replication
    module Witness
      module_function

      FUNCTION = 'vs_witness_vote(uuid, smallint, smallint, integer)'.freeze

      # The witness's schema and function, in its database (conn: a user
      # allowed to create them), for the cluster `epoch`; the peer role's
      # password set when given (a role is the server's).
      def install!(conn, epoch:, password: nil)
        role = Schema.peer_role
        conn.execute(Schema.role_sql(conn, password)) if password
        conn.execute(<<~SQL)
          CREATE SCHEMA IF NOT EXISTS #{SCHEMA};
          CREATE TABLE IF NOT EXISTS #{SCHEMA}.vs_witness (
            singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
            epoch uuid NOT NULL,
            vote smallint,             -- the primary it backs (an origin)
            voted_at timestamptz,      -- since when
            renewed_at timestamptz,    -- last granted or renewed: kept a lease after this
            renewed_by smallint        -- the node that asked
          );
          INSERT INTO #{SCHEMA}.vs_witness (epoch) VALUES (#{conn.quote(epoch)})
            ON CONFLICT (singleton) DO UPDATE SET epoch = EXCLUDED.epoch,
              vote = CASE WHEN #{SCHEMA}.vs_witness.epoch = EXCLUDED.epoch THEN #{SCHEMA}.vs_witness.vote END,
              renewed_at = CASE WHEN #{SCHEMA}.vs_witness.epoch = EXCLUDED.epoch THEN #{SCHEMA}.vs_witness.renewed_at END;

          CREATE OR REPLACE FUNCTION #{SCHEMA}.vs_witness_vote(p_epoch uuid, p_primary smallint, p_node smallint, p_lease_ms integer) RETURNS jsonb
          LANGUAGE plpgsql SECURITY DEFINER SET search_path = #{SCHEMA}, pg_catalog AS $$
          DECLARE w vs_witness; live boolean;
          BEGIN
            SELECT * INTO w FROM vs_witness FOR UPDATE;
            IF NOT FOUND THEN RETURN jsonb_build_object('status', 'uninitialized'); END IF;
            IF w.epoch <> p_epoch THEN RETURN jsonb_build_object('status', 'epoch'); END IF;
            live := w.vote IS NOT NULL AND w.renewed_at > now() - make_interval(secs => p_lease_ms / 1000.0);
            IF p_primary IS NOT NULL AND (NOT live OR w.vote = p_primary) THEN
              UPDATE vs_witness SET vote = p_primary, voted_at = CASE WHEN live THEN w.voted_at ELSE now() END,
                renewed_at = now(), renewed_by = p_node;
              RETURN jsonb_build_object('status', 'active', 'vote', p_primary, 'granted', true);
            END IF;
            RETURN jsonb_build_object('status', 'active', 'vote', CASE WHEN live THEN w.vote END, 'granted', false);
          END $$;
          REVOKE ALL ON FUNCTION #{SCHEMA}.#{FUNCTION} FROM PUBLIC;
          DO $$ BEGIN
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{role}') THEN
              EXECUTE 'GRANT USAGE ON SCHEMA #{SCHEMA} TO #{role}';
              EXECUTE 'GRANT EXECUTE ON FUNCTION #{SCHEMA}.#{FUNCTION} TO #{role}';
            END IF;
          END $$;
        SQL
      end

      # Records the witness in membership (on a data node: the row replicates
      # to the others), with an origin number of its own (never used for
      # changes; it keeps vs_peer_status apart). Again under the same name:
      # its address updated.
      def register!(conn, node:, conninfo:)
        s = SCHEMA
        conn.transaction do
          conn.execute("LOCK TABLE #{s}.vs_nodes IN EXCLUSIVE MODE")
          if conn.select_value("SELECT 1 FROM #{s}.vs_nodes WHERE node = #{conn.quote(node)} AND state = 'active'")
            raise ArgumentError, "#{node} is a data node"
          end
          if conn.select_value("SELECT 1 FROM #{s}.vs_nodes WHERE node = #{conn.quote(node)} AND state = 'witness'")
            conn.execute("UPDATE #{s}.vs_nodes SET conninfo = #{conn.quote(conninfo)} WHERE node = #{conn.quote(node)} AND state = 'witness'")
          else
            origin = conn.select_value(<<~SQL).to_i
              SELECT greatest((SELECT max(origin) FROM #{s}.vs_nodes), (SELECT origin FROM #{s}.vs_state), (SELECT max(origin) FROM #{s}.vs_positions),
                              (SELECT max(origin) FROM #{s}.vs_transactions), 0) + 1
            SQL
            conn.execute("INSERT INTO #{s}.vs_nodes (origin, node, conninfo, state) VALUES (#{origin}, #{conn.quote(node)}, #{conn.quote(conninfo)}, 'witness')")
          end
        end
      end

      # The witnesses: [origin, node, conninfo].
      def all(conn)
        conn.select_rows("SELECT origin, node, conninfo FROM #{SCHEMA}.vs_nodes WHERE state = 'witness' ORDER BY origin")
            .map { |origin, node, info| [ origin.to_i, node, info ] }
      end

      # Asks a witness (sql: a connection to it) for `primary` (nil: only
      # what it backs), as node `me`: {'status', 'vote', 'granted'}.
      def ask(sql, epoch:, primary:, me:, lease:)
        JSON.parse(sql.exec_params("SELECT #{SCHEMA}.vs_witness_vote($1::uuid, $2::smallint, $3::smallint, $4::integer)",
                                   [ epoch, primary, me, (lease * 1000).to_i ]).getvalue(0, 0))
      end
    end
  end
end
