# The app's writes that a cluster would refuse (VS001, §10), found by its
# tests, where replication is off: an INSERT or UPDATE setting a claimed
# unique index's columns (a replicated table's unique index the app's code
# hasn't declared vs_unique_after_the_fact) without a claim: insert_all,
# upsert_all, update_all, update_columns, raw SQL. A record's own save claims
# first (Claiming): not these. Each fails the test there and then (Unclaimed),
# saying what to do, instead of the write being refused on the cluster only.
#
#   # test/test_helper.rb (the replication generator adds it)
#   VueScaffold::Replication::WriteCheck.enable!
#
# Enabling also checks the declarations against the test database (names
# that name nothing: a typo, an index a migration renamed). Writes under
# `SET LOCAL vs.unclaimed = on` (settled after the fact), to a table whose
# values were claimed in the same transaction (Claiming.claim!,
# claim_records!), and a test's own fixtures (WriteCheck.unchecked { }) pass.
module VueScaffold
  module Replication
    module WriteCheck
      class Unclaimed < StandardError; end

      module_function

      def enable!(conn = ActiveRecord::Base.connection)
        Declarations.verify!(conn)
        @indexes = claimed_indexes(conn)
        ActiveRecord::Base.include(Saving) unless ActiveRecord::Base < Saving
        @subscriber ||= ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
          check!(payload) unless payload[:exception]
        end
        true
      end

      def disable!
        ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
        @subscriber = nil
      end

      def enabled? = !@subscriber.nil?

      # { "schema.table" => [[index, [columns]]] }: each replicated table's claimed unique indexes
      def claimed_indexes(conn)
        d = Declarations.lists
        Attach.candidates(conn, local: d[:local]).to_h do |table|
          [ table, Uniques.indexes(conn, table, opt_out: d[:unique_opt_out].fetch(table, [])).select(&:claimed).map { |ix| [ ix.name, ix.columns ] } ]
        end.reject { |_, ixs| ixs.empty? }
      end

      WRITE = /\A\s*(INSERT\s+INTO|UPDATE)\s+((?:"[^"]+"|\w+)(?:\.(?:"[^"]+"|\w+))?)/i

      # A test's own data, written straight to the tables (a fixture made
      # without callbacks): not the app's writes, not checked. Tests only.
      def unchecked
        previous = Thread.current[:vs_write_check_off]
        Thread.current[:vs_write_check_off] = true
        yield
      ensure
        Thread.current[:vs_write_check_off] = previous
      end

      def check!(payload)
        return if Thread.current[:vs_write_check_off]
        sql = payload[:sql].to_s
        if sql.match?(/\A\s*SET\s+LOCAL\s+vs\.unclaimed\s*=\s*'?on/i)
          return mark!(payload[:connection], :all)
        end
        match = sql.match(WRITE) or return
        table = Declarations.qualified(match[2].delete('"'))
        indexes = @indexes[table] or return
        return if own_save?(payload[:name], table) || marked?(payload[:connection], table)
        insert = match[1].upcase.start_with?('INSERT')
        set = insert ? inserted_columns(sql, match.end(0)) : updated_columns(sql)
        hit = indexes.select { |_, columns| set.nil? || columns.intersect?(set) }
        return if hit.empty?
        source = Refusals.source
        raise Unclaimed, "#{payload[:name] || 'SQL'} sets #{table}'s unique #{hit.map(&:first).join(', ')} without a claim: " \
                         'a cluster refuses it (VS001). If a duplicate there just merges (a join table, a sync\'s copy), declare it on the model ' \
                         "(vs_unique_after_the_fact #{hit.map { |ix, _| ":#{ix.split('.').last}" }.join(', ')}); else save the record " \
                         "through Active Record, or claim first (Replication::Claiming.claim!)#{" (at #{source})" if source}"
      end

      # the record's own INSERT or UPDATE, inside its save (which claims first)
      def own_save?(name, table)
        saving = Thread.current[:vs_write_check_saving] or return false
        model = saving.last or return false
        name.to_s.match?(/\A#{Regexp.escape(model.name)} (Create|Update)\z/) && Declarations.qualified(model.table_name) == table
      end

      # (INSERT INTO t (a, b) ...: its columns; none listed: nil, every column)
      def inserted_columns(sql, from)
        rest = sql[from..].to_s.lstrip
        return nil unless rest.start_with?('(')
        rest[1...rest.index(')').to_i].split(',').map { |c| c.strip.delete('"') }
      end

      # (UPDATE t SET a = ..., "b" = ... WHERE: the columns set)
      def updated_columns(sql)
        set = sql[/\bSET\s+(.*?)(?:\s+(?:WHERE|FROM|RETURNING)\s|\z)/im, 1] or return nil
        set.scan(/(?:\A|,)\s*"?(\w+)"?\s*=/).flatten
      end

      def mark!(connection, table)
        return unless connection&.transaction_open? # (outside one, SET LOCAL does nothing either)
        transaction = connection.current_transaction
        (Thread.current[:vs_write_check_marks] ||= {}.compare_by_identity)[transaction] = ((Thread.current[:vs_write_check_marks][transaction] || []) | [ table ])
      end

      def marked?(connection, table)
        transaction = connection&.current_transaction or return false
        marks = Thread.current[:vs_write_check_marks]&.[](transaction) or return false
        !transaction.state.finalized? && (marks.include?(:all) || marks.include?(table))
      end

      # (Claiming.claim!: the values of `table` claimed in this transaction)
      def claimed!(table) = enabled? && mark!(ActiveRecord::Base.connection, Declarations.qualified(table))

      # around every save: whose save is under way (its own statements claimed)
      module Saving
        extend ActiveSupport::Concern
        included { around_save :vs_write_check_saving }

        def vs_write_check_saving
          (Thread.current[:vs_write_check_saving] ||= []).push(self.class)
          yield
        ensure
          Thread.current[:vs_write_check_saving].pop
        end
      end
    end
  end
end
