require 'pg'
require 'json'
require 'timeout'

# A PG::Connection with the few methods of an Active Record connection the
# replication code uses, so it runs the same in the replicator process (plain
# PG connections) and inside the app.
module VueScaffold
  module Replication
    class Sql
      attr_reader :pg

      def self.connect(conninfo) = new(PG.connect(conninfo).tap { |pg| pg.set_notice_processor { nil } })

      # A connection to a peer: a peer gone silent (its route dropped, its
      # server off without a word) is an error within about half a minute,
      # not a sender waiting on it for TCP's own 15 minutes (or for ever).
      PEER_TCP = 'connect_timeout=5 keepalives=1 keepalives_idle=10 keepalives_interval=5 keepalives_count=3 tcp_user_timeout=30000'.freeze

      # And a call that doesn't finish: the peer stops it after
      # statement_timeout (a lock it waits on for ever), and this side gives
      # up a little later (an answer that never comes back): an error, so the
      # sender logs it and connects again, never a sender silent for good.
      STATEMENT_TIMEOUT = 120
      DEADLINE = 150

      class Timeout < PG::Error; end

      def self.peer(conninfo, credentials = nil, statement_timeout: STATEMENT_TIMEOUT, deadline: DEADLINE)
        connect([ conninfo, credentials, PEER_TCP ].compact.join(' ')).tap do |sql|
          sql.execute("SET statement_timeout = '#{statement_timeout.to_i}s'")
          sql.deadline = deadline
        end
      end

      attr_accessor :deadline

      def initialize(pg)
        @pg = pg
      end

      def execute(sql) = call { @pg.exec(sql) }
      def exec_params(sql, params) = call { @pg.exec_params(sql, params) }
      def select_rows(sql) = execute(sql).values
      def select_value(sql) = execute(sql).values.dig(0, 0)
      def select_values(sql) = execute(sql).values.map(&:first)
      def call(&block)
        return block.call unless @deadline
        ::Timeout.timeout(@deadline, Timeout, "no answer within #{@deadline}s", &block)
      rescue Timeout
        @pg.cancel rescue nil
        @pg.finish rescue nil
        raise
      end

      def quote(value) = value.nil? ? 'NULL' : @pg.escape_literal(value.to_s)
      def quote_column_name(name) = @pg.quote_ident(name.to_s)

      def transaction
        @pg.exec('BEGIN')
        result = yield
        @pg.exec('COMMIT')
        result
      rescue Exception # rubocop:disable Lint/RescueException
        @pg.exec('ROLLBACK') rescue nil
        raise
      end

      # (never raises: called from ensure blocks, where an error would hide the
      # first one or end a sender's thread)
      def close
        @pg.close unless @pg.finished?
      rescue StandardError
        nil
      end
    end
  end
end
