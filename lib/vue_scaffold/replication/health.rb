# GET /_vs/replication/health (§15): for load balancers and monitoring. 200
# when this node takes writes, 503 otherwise (joining, stopped: restored from a
# backup, ...); the body says why, and what each peer still lacks.
module VueScaffold
  module Replication
    class Health
      PATH = '/_vs/replication/health'.freeze

      def initialize(app)
        @app = app
      end

      def call(env)
        return @app.call(env) unless env['PATH_INFO'] == PATH && env['REQUEST_METHOD'] == 'GET'
        body = ActiveRecord::Base.connection_pool.with_connection { |conn| self.class.report(conn) }
        [ body[:status] == 'active' ? 200 : 503, { 'content-type' => 'application/json', 'cache-control' => 'no-store' }, [ JSON.generate(body) ] ]
      rescue StandardError => e
        [ 503, { 'content-type' => 'application/json' }, [ JSON.generate(status: 'error', error: e.class.name) ] ]
      end

      def self.report(conn)
        me = Node.state(conn) or return { status: 'uninitialized' }
        head = conn.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{me[:origin]}").to_i
        peers = Node.peers(conn).map do |origin, node, _|
          acked, at = conn.select_rows("SELECT seq, updated_at FROM #{SCHEMA}.vs_peer_positions WHERE peer = #{origin} AND origin = #{me[:origin]}").first
          pending = conn.select_value("SELECT count(*) FROM #{SCHEMA}.vs_transactions WHERE origin = #{me[:origin]} AND seq > #{acked.to_i}").to_i
          { node: node, origin: origin, pending: pending, acknowledged_at: at }
        end
        { status: me[:state], reason: me[:reason], node: me[:node], origin: me[:origin], head: head, peers: peers,
          held: conn.select_value("SELECT count(*) FROM #{SCHEMA}.vs_held").to_i,
          staging: conn.select_value("SELECT count(*) FROM #{SCHEMA}.vs_staging").to_i }.compact
      end
    end
  end
end
