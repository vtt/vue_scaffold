# Delivers this node's changes to one peer (§7.2–7.4): reads the transactions
# after the peer's position from the local log, turns column numbers into
# names, reads large values from their rows, and calls vs_apply on the peer.
module VueScaffold
  module Replication
    class Sender
      BATCH_TRANSACTIONS = 200
      BATCH_CHANGES = 1000
      BATCH_BYTES = 1_000_000

      attr_reader :peer_origin

      # local, peer: Sql connections; peer_origin: the peer's origin number.
      def initialize(local, peer, peer_origin:)
        @local = local
        @peer = peer
        @peer_origin = peer_origin.to_i
        @names = {}
      end

      def me = (@me ||= Node.state(@local))

      # The peer's own account of what it holds (§7.3); refreshes our record.
      def hello!
        result = JSON.parse(@peer.exec_params("SELECT #{SCHEMA}.vs_hello($1::uuid, $2::smallint)", [ me[:epoch], me[:origin] ]).getvalue(0, 0))
        raise Refused.new(result['status'], "peer #{@peer_origin}: #{result['status']}") unless result['status'] == 'active'
        record!(result['positions'])
        result
      end

      # Sends batches until the peer has everything; returns the number of
      # transactions sent.
      def deliver!
        sent = 0
        loop do
          position = known_position(me[:origin])
          txs = @local.exec_params(<<~SQL, [ me[:origin], position, BATCH_TRANSACTIONS ]).values
            SELECT origin, seq, xid::text, at FROM #{SCHEMA}.vs_transactions
            WHERE origin = $1 AND seq > $2 ORDER BY seq LIMIT $3
          SQL
          break if txs.empty?
          batch, blobs, count = build(txs)
          result = apply(batch, blobs)
          record!(result['positions'])
          sent += count
          break if count == txs.size && txs.size < BATCH_TRANSACTIONS
        end
        sent
      end

      private

      def known_position(origin)
        @local.select_value("SELECT seq FROM #{SCHEMA}.vs_peer_positions WHERE peer = #{@peer_origin} AND origin = #{origin.to_i}").to_i
      end

      # The peer's positions, from its reply: our record of it (§7.3).
      def record!(positions)
        return if positions.nil? || positions.empty?
        values = positions.map { |origin, seq| "(#{@peer_origin}, #{origin.to_i}, #{seq.to_i}, now())" }.join(', ')
        @local.execute(<<~SQL)
          INSERT INTO #{SCHEMA}.vs_peer_positions (peer, origin, seq, updated_at) VALUES #{values}
          ON CONFLICT (peer, origin) DO UPDATE SET seq = EXCLUDED.seq, updated_at = EXCLUDED.updated_at
        SQL
      end

      def apply(batch, blobs)
        encoder = PG::TextEncoder::Array.new(elements_type: PG::TextEncoder::Bytea.new)
        result = JSON.parse(@peer.exec_params("SELECT #{SCHEMA}.vs_apply($1::uuid, $2::jsonb, $3::bytea[])",
                                              [ me[:epoch], JSON.generate(batch), encoder.encode(blobs) ]).getvalue(0, 0))
        raise Refused.new(result['status'], "peer #{@peer_origin}: #{result['status']} #{result['reason']}".strip) unless result['status'] == 'ok'
        result
      end

      # Whole transactions, within the batch limits (at least one).
      def build(txs)
        xids = txs.map { |row| row[2] }
        changes = @local.exec_params(<<~SQL, [ me[:origin], PG::TextEncoder::Array.new.encode(xids) ]).values.group_by(&:first)
          SELECT c.xid::text, t.name, c.id, c.op, c.v, c.b, c.cols, c.vals
          FROM #{SCHEMA}.vs_changes c JOIN #{SCHEMA}.vs_tables t ON t.num = c.tbl
          WHERE c.origin = $1 AND c.xid = ANY($2::xid8[]) ORDER BY c.xid, c.n
        SQL
        out = []
        blobs = []
        size = 0
        total = 0
        txs.each do |origin, seq, xid, at|
          rows = changes.fetch(xid, [])
          break if out.any? && (total + rows.size > BATCH_CHANGES || size > BATCH_BYTES)
          list = rows.filter_map { |_, table, id, op, v, b, cols, vals| change(table, id, op, v, b, cols, vals, blobs) }
          size += list.sum { |c| c.to_s.bytesize }
          total += rows.size
          out << { 'origin' => origin.to_i, 'seq' => seq.to_i, 'xid' => xid, 'at' => at, 'changes' => list }
        end
        size += blobs.sum(&:bytesize)
        [ { 'txs' => out }, blobs, out.size ]
      end

      # One change for the batch, or nil when it has nothing left to say (its
      # row is gone, so the delete that follows says it).
      def change(table, id, op, v, b, cols, vals, blobs)
        entry = { 't' => table, 'id' => id, 'op' => op, 'v' => v.to_i, 'b' => b&.to_i }
        return entry if op == 'D'
        names = names(table)
        small = vals ? JSON.parse(vals) : {}
        # column numbers to names; '^N' (a parent's life, §9.5) to '^name'
        entry['vals'] = small.transform_keys { |key| key.start_with?('^') ? "^#{names.fetch(key[1..].to_i)}" : names.fetch(key.to_i) }
        large = PG::TextDecoder::Array.new.decode(cols).map(&:to_i) - small.keys.reject { |key| key.start_with?('^') }.map(&:to_i)
        return entry if large.empty?
        large_names = large.map { |attnum| names.fetch(attnum) }
        row = read_large(table, id, large_names)
        return nil unless row # deleted since: the delete is in the log
        sync = JSON.parse(row.shift || '{}')
        # another life of the row (deleted and restored since): this change's
        # life is over, its delete is in the log, and the restore carries its own
        return nil unless sync['_'].to_i == (op == 'I' ? v : b).to_i
        refs = {}
        large_names.zip(row).each do |name, bytes|
          current = (sync[name] || sync['_']).to_i
          # a later write to this column carries its own value (§6.2); an insert
          # always sends the current value, since a row needs all its columns
          next if op == 'U' && current != v.to_i
          blobs << PG::Connection.unescape_bytea(bytes) if bytes
          refs[name] = blobs.size if bytes
          entry['vals'][name] = nil unless bytes
        end
        entry['blobs'] = refs if refs.any?
        entry
      end

      def read_large(table, id, columns)
        types = column_types(table)
        selects = columns.map do |name|
          q = @local.quote_column_name(name)
          types[name] == 'bytea' ? q : "convert_to(#{q}::text, 'UTF8')"
        end
        result = @local.exec_params("SELECT __vs_sync__::text, #{selects.join(', ')} FROM #{table} WHERE id = $1", [ id ])
        result.ntuples.zero? ? nil : result.values.first
      end

      def names(table)
        @names[table] ||= @local.select_rows(<<~SQL).to_h { |num, name| [ num.to_i, name ] }
          SELECT attnum, attname FROM pg_attribute WHERE attrelid = #{@local.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped
        SQL
      end

      def column_types(table)
        (@types ||= {})[table] ||= @local.select_rows(<<~SQL).to_h
          SELECT attname, format_type(atttypid, NULL) FROM pg_attribute WHERE attrelid = #{@local.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped
        SQL
      end
    end
  end
end
