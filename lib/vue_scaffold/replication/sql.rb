require 'pg'
require 'json'

# A PG::Connection with the few methods of an Active Record connection the
# replication code uses, so it runs the same in the replicator process (plain
# PG connections) and inside the app.
module VueScaffold
  module Replication
    class Sql
      attr_reader :pg

      def self.connect(conninfo) = new(PG.connect(conninfo).tap { |pg| pg.set_notice_processor { nil } })

      def initialize(pg)
        @pg = pg
      end

      def execute(sql) = @pg.exec(sql)
      def exec_params(sql, params) = @pg.exec_params(sql, params)
      def select_rows(sql) = @pg.exec(sql).values
      def select_value(sql) = @pg.exec(sql).values.dig(0, 0)
      def select_values(sql) = @pg.exec(sql).values.map(&:first)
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

      def close = (@pg.close unless @pg.finished?)
    end
  end
end
