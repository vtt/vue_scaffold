# Rails saves claim their unique values across the cluster first (§10):
# included into ActiveRecord::Base when replication is on. A value taken on
# any live node is the usual validation error ("has already been taken") on
# the index's first column; no answer in time, an error to try again. A save
# that rolls back withdraws its claims.
#
# Writes that skip callbacks (update_all, insert_all, raw SQL) get VS001 from
# the database when they set a unique value: claim first
# (VueScaffold::Replication::Claiming.claim!), or write under
# `SET LOCAL vs.unclaimed = on` (then it's settled after the fact, §11.2).
module VueScaffold
  module Replication
    module Claiming
      extend ActiveSupport::Concern

      included do
        before_save :vs_claim_unique_values
        after_rollback :vs_withdraw_claims
      end

      class_methods do
        # "schema.table" as replication names it.
        def vs_replicated_table
          name = table_name.to_s
          name.include?('.') ? name : "public.#{name}"
        end
      end

      private

      def vs_claim_unique_values
        return unless Replication.enabled? && Claiming.claimed?(self.class.vs_replicated_table)
        return if self.class.primary_key != 'id'
        self.id ||= SecureRandom.uuid_v7
        row = Claiming.row(self) { |attr| self[attr] }
        old = new_record? ? nil : Claiming.row(self) { |attr| attribute_in_database(attr) }
        result = Claiming.claim!(self.class.vs_replicated_table, id, row, old)
        @vs_claims = result.wanted if result.ok?
        return if result.ok?
        if result.status == :taken
          column = Claiming.index_columns(result.index).find { |c| has_attribute?(c) } || :base
          errors.add(column, :taken)
        else
          errors.add(:base, I18n.t('replication.claim_busy', default: "Couldn't check this with the other sites; try again."))
        end
        throw :abort
      end

      def vs_withdraw_claims
        return unless @vs_claims.present?
        Claiming.withdraw!(id, @vs_claims)
        @vs_claims = nil
      end

      module_function

      REFRESH = 30
      # How long a save waits for a value claimed by another record at the same moment.
      mattr_accessor :limit, default: Claims::LIMIT

      # Claims on this node (the save's own connection, so they go with its
      # transaction) and on every live peer (this process's connections).
      def claim!(table, id, row, old = nil)
        WriteCheck.claimed!(table) # (the tests: this table's writes in this transaction claimed)
        local = Sql.new(ActiveRecord::Base.connection.raw_connection)
        Claims.new(local, peers, limit: limit).claim(table, id, row, old)
      end

      # Claims the unique values of records written without their own saves
      # (a bulk insert of them: the recycle bin's recovery), each as its save
      # would: { claims: [[id, wanted]] } (withdrawn by the caller if its
      # transaction rolls back), or { refused: record, status: :taken | :busy }
      # (those claimed before it withdrawn). Replication off: nothing to claim.
      def claim_records!(model, records)
        table = model.table_name.to_s.include?('.') ? model.table_name.to_s : "public.#{model.table_name}"
        WriteCheck.claimed!(table) # (the tests: these writes claimed)
        return { claims: [] } unless Replication.enabled? && claimed?(table) && model.primary_key == 'id'
        claims = []
        records.each do |record|
          record.id ||= SecureRandom.uuid_v7
          result = claim!(table, record.id, row(record) { |attr| record[attr] })
          if result.ok?
            claims << [ record.id, result.wanted ]
          else
            claims.each { |id, wanted| withdraw!(id, wanted) }
            return { refused: record, status: result.status == :taken ? :taken : :busy }
          end
        end
        { claims: claims }
      end

      def withdraw!(id, wanted)
        local = Sql.new(ActiveRecord::Base.connection.raw_connection)
        Claims.new(local, peers).withdraw_all(id, wanted)
      rescue StandardError => e
        VueScaffold.debug("replication: withdrawing claims failed (#{e.class}); the crashed-claimant check frees them")
      end

      # A record's columns as stored (values serialized for the database), for
      # vs_keys (as JSON): only those its table's unique indexes read (their
      # columns, expressions and conditions), and the id; the others aren't
      # needed for the keys, and were sent with every save (found: postgrid's
      # o365.attachments, a file's whole content, twice: the new row and the
      # old; and one not UTF-8 couldn't be made JSON, its mirror failing).
      # Values as PostgreSQL reads them from JSON text: an array as its
      # literal (the adapter's Array::Data became its inspect string: found
      # with o365.messages.mentions, every save of a mirrored message
      # failing), bytea as hex.
      def row(record)
        used = table_columns(record.class.vs_replicated_table)
        record.class.columns.each_with_object({}) do |column, row|
          next unless column.name == 'id' || used.nil? || used.include?(column.name)
          value = record.class.type_for_attribute(column.name).serialize(yield(column.name))
          row[column.name] = case value
                             when ActiveModel::Type::Binary::Data then "\\x#{value.to_s.unpack1('H*')}"
                             when array_data then value.encoder.encode(value.values)
                             else value
                             end
        end
      end

      def array_data = (defined?(ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Array::Data) ? ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Array::Data : Class.new)

      # Tables with claimed unique indexes, and the columns of each index
      # (cached for REFRESH seconds per process).
      def claimed?(table) = info[:claimed].include?(table)
      def index_columns(index) = info[:columns].fetch(index, [])
      # the columns a table's unique indexes read (nil: not known, all of them)
      def table_columns(table) = info[:tables][table]

      def info
        @info_lock ||= Mutex.new
        @info_lock.synchronize do
          return @info if @info && Process.clock_gettime(Process::CLOCK_MONOTONIC) - @info_at < REFRESH
          conn = ActiveRecord::Base.connection
          # not installed yet (setup not run): nothing claimed. Asked, not
          # tried: a failed query would abort the caller's transaction (a
          # write at boot, a job queued, inside one) even once rescued
          return NOT_INSTALLED unless conn.select_value("SELECT to_regclass('#{SCHEMA}.vs_tables') IS NOT NULL")
          claimed = conn.select_values("SELECT name FROM #{SCHEMA}.vs_tables WHERE claimed AND to_regclass(name) IS NOT NULL") # (a table dropped, its row still there: not read)
          indexes = claimed.to_h { |t| [ t, Uniques.indexes(conn, t) ] }
          columns = indexes.values.flatten.to_h { |ix| [ ix.name, ix.columns ] }
          tables = indexes.transform_values { |ixs| ixs.flat_map(&:columns).uniq }
          @info_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @info = { claimed: claimed, columns: columns, tables: tables }
        end
      end

      NOT_INSTALLED = { claimed: [].freeze, columns: {}.freeze, tables: {}.freeze }.freeze

      # This process's connections to the live peers: [[origin, conn]], kept
      # open, re-read from membership every REFRESH seconds. A peer that can't
      # be reached isn't retried for a while (it counts as down meanwhile).
      def peers
        @peers_lock ||= Mutex.new
        @peers_lock.synchronize do
          if @peers.nil? || Process.clock_gettime(Process::CLOCK_MONOTONIC) - @peers_at > REFRESH
            known = Node.peers(ActiveRecord::Base.connection)
            (@peers || {}).each { |origin, conn| conn.close unless known.any? { |o, _, _| o == origin } }
            @peers = known.to_h { |origin, _, info| [ origin, (@peers || {})[origin] || Peer.new(info, Replication.settings&.peer_credentials) ] }
            @peers_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          end
          @peers.select { |_, peer| peer.available? }.to_a
        end
      end

      def reset!
        (@peers || {}).each_value(&:close)
        @info = @peers = nil
      end

      # A peer connection shared by a process's threads (one call at a time).
      class Peer
        RETRY_AFTER = 10

        def initialize(conninfo, credentials)
          @conninfo = [ conninfo, credentials, 'connect_timeout=2 keepalives_idle=10 keepalives_interval=5 keepalives_count=3 tcp_user_timeout=10000' ].compact.join(' ')
          @lock = Mutex.new
        end

        def available?
          return true if @sql
          return false if @failed_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) - @failed_at < RETRY_AFTER
          @sql = Sql.connect(@conninfo).tap { |s| s.execute("SET statement_timeout = '#{Claims::TIMEOUT}s'") }
          true
        rescue PG::Error
          @failed_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          false
        end

        def exec_params(sql, params)
          @lock.synchronize { @sql.exec_params(sql, params) }
        rescue PG::ConnectionBad, PG::UnableToSend
          @sql&.close rescue nil
          @sql = nil
          @failed_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise
        end

        def pg = @sql&.pg || Object.new.tap { |o| def o.cancel = nil }
        def close = (@sql&.close rescue nil)
      end
    end
  end
end
