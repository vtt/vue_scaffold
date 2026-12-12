# Each peer as this node's replicator finds it (admin.vs_peer_status, §15):
# when it last answered, and the error since when it hasn't.
module VueScaffold
  module Replication
    module Status
      module_function

      def contact!(conn, peer)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_peer_status (peer, contacted_at) VALUES (#{peer.to_i}, now())
          ON CONFLICT (peer) DO UPDATE SET contacted_at = now(), error = NULL, error_at = NULL, error_since = NULL
        SQL
      end

      def error!(conn, peer, message)
        conn.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_peer_status (peer, error, error_at, error_since) VALUES (#{peer.to_i}, #{conn.quote(message[0, 500])}, now(), now())
          ON CONFLICT (peer) DO UPDATE SET error = EXCLUDED.error, error_at = now(),
            error_since = coalesce(#{SCHEMA}.vs_peer_status.error_since, now())
        SQL
      end

      # {origin => {contacted_at:, error:, error_since:}}
      def peers(conn)
        conn.select_rows("SELECT peer, contacted_at, error, error_since FROM #{SCHEMA}.vs_peer_status").to_h do |peer, at, error, since|
          [ peer.to_i, { contacted_at: at && Time.parse(at.to_s), error: error, error_since: since && Time.parse(since.to_s) } ]
        end
      end
    end
  end
end
