# Delivers to one peer (§7.2–7.5): this node's own changes, and those of other
# origins the peer has been missing for a while (relay). Reads the transactions
# after the peer's position from the local log, turns column numbers into
# names, reads large values from their rows, and calls vs_apply on the peer.
module VueScaffold
  module Replication
    class Sender
      BATCH_TRANSACTIONS = 200
      BATCH_CHANGES = 1000
      BATCH_BYTES = 1_000_000
      # A transaction with more changes than this is sent alone, in parts (§7.4).
      LARGE = 10_000
      PART = 2_000
      # Another origin's changes are relayed to a peer that has lacked them
      # this long (it's probably cut off from their origin, §7.5).
      RELAY_AFTER = 10
      # A change's values (jsonb, % its expression) as {key: each value's own
      # text}: jsonb keeps a numeric's text as written (raw_values)
      RAW_VALS = '(SELECT jsonb_object_agg(e.key, e.value::text) FROM jsonb_each(%s) e)::text'.freeze

      attr_reader :peer_origin

      # local, peer: Sql connections; peer_origin: the peer's origin number.
      def initialize(local, peer, peer_origin:, large: LARGE, part: PART, relay_after: RELAY_AFTER)
        @local = local
        @peer = peer
        @peer_origin = peer_origin.to_i
        @large = large
        @part = part
        @relay_after = relay_after
        @behind_since = {}
        @names = {}
        @staging = {}
      end

      # The peer's clock minus this node's (ms), as last measured (§5.3).
      attr_reader :clock_offset

      def me = (@me ||= Node.state(@local))

      # The peer's own account of what it holds (§7.3); refreshes our record.
      def hello!(tries = 3)
        head = own_head
        @local_clock = Clock.local_offset(@local) # (this node's database clock against this host's: the reference)
        result = nil
        clock = Clock.measure do
          result = JSON.parse(@peer.exec_params("SELECT #{SCHEMA}.vs_hello($1::uuid, $2::smallint, $3::bigint)", [ me[:epoch], me[:origin], head ]).getvalue(0, 0))
          result['now']
        end
        if result['status'] == 'origin_conflict'
          # the peer's database says it's this node: a copy of it not joined
          # yet (a database being replaced: rejoin under way): nothing to send
          raise Refused.new('copy', "peer #{@peer_origin}: a copy of this node, not joined yet") if result['node'] == me[:node]
          # another node with this node's origin (two joins at once?): every
          # change of either would be taken for the other's (§12.2); it stops
          # itself the same way when it says hello here
          Node.stop!(@local, "#{result['node']} has this node's origin (#{me[:origin]}): two nodes joined with one origin; copy a live node and rejoin each")
          raise Refused.new('origin_conflict', "peer #{@peer_origin} (#{result['node']}) has this node's origin #{me[:origin]}")
        end
        if result['status'] == 'restored' && result.dig('positions', me[:origin].to_s).to_i <= own_head.to_i
          # the head sent was stale, not this database: the peer took more of
          # ours by another way (relayed) while the hello waited on a slow link
          # (found by the soak test: a node stopped for nothing); asked again
          raise Refused.new('stale_head', "peer #{@peer_origin}: took more of this node's changes while the hello waited; again later") if tries <= 1
          return hello!(tries - 1)
        end
        if result['status'] == 'restored'
          # the peer holds more of our changes than we do: this database was
          # restored from a backup (§12.3); writing on would reuse their numbers
          Node.stop!(@local, "restored from a backup: #{result['node']} holds transactions of this node this database doesn't have; copy a live node and rejoin")
        end
        raise Refused.new(result['status'], "peer #{@peer_origin}: #{result['status']}") unless result['status'] == 'active'
        clock!(clock)
        if result.dig('positions', me[:origin].to_s).to_i < known_position(me[:origin])
          # the peer holds less of ours than it acknowledged: it was restored
          raise Refused.new('peer_restored', "peer #{@peer_origin} (#{result['node']}) holds less than it acknowledged: restored from a backup? not delivering to it")
        end
        record!(result['positions'])
        # its own head: what a node back from an outage lacks most (§15), and
        # a tombstone's fence (§9.4); 0 when it never wrote (recorded too: a
        # head unknown held every tombstone)
        record!({ @peer_origin => result['head'].to_i }) if result.key?('head')
        @staging = result['staging'] || {}
        @hello_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result
      end

      def own_head = @local.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{me[:origin]}")

      # Seconds since the last hello (a busy peer: one now and then still, for its clock).
      def hello_age = @hello_at ? Process.clock_gettime(Process::CLOCK_MONOTONIC) - @hello_at : Float::INFINITY

      # Sends this node's changes until the peer has them all, then relays
      # other origins' the peer has lacked for relay_after seconds; returns
      # the number of transactions sent.
      def deliver!
        deliver_origin(me[:origin]) + relay!
      end

      # Other origins' transactions this node holds and the peer lacks (§7.5):
      # sent once the peer has lacked them for relay_after seconds (a peer
      # still connected to their origin gets them from there meanwhile).
      def relay!
        ours = @local.select_rows("SELECT origin, seq FROM #{SCHEMA}.vs_positions WHERE origin NOT IN (#{me[:origin]}, #{@peer_origin})")
        ours.sum do |origin, seq|
          origin = origin.to_i
          if known_position(origin) >= seq.to_i
            @behind_since.delete(origin)
            next 0
          end
          since = (@behind_since[origin] ||= Process.clock_gettime(Process::CLOCK_MONOTONIC))
          next 0 if Process.clock_gettime(Process::CLOCK_MONOTONIC) - since < @relay_after
          deliver_origin(origin)
        end
      end

      def deliver_origin(origin)
        sent = 0
        loop do
          position = known_position(origin)
          return sent unless complete_after?(origin, position)
          txs = @local.exec_params(<<~SQL, [ origin, position, BATCH_TRANSACTIONS ]).values
            SELECT origin, seq, xid::text, at, size, splittable FROM #{SCHEMA}.vs_transactions
            WHERE origin = $1 AND seq > $2 ORDER BY seq LIMIT $3
          SQL
          break if txs.empty?
          if txs.first[4].to_i > @large
            send_large(txs.first)
            sent += 1
            next
          end
          small = txs.take_while { |row| row[4].to_i <= @large }
          batch, blobs, count = build(origin, small, after: position)
          result = apply(batch, blobs)
          record!(result['positions'])
          next if result['status'] == 'resume' # (the peer holds less than our record said: from where it is)
          sent += count
          break if count == txs.size && txs.size < BATCH_TRANSACTIONS
        end
        sent
      end

      private

      # Whether this node's log of origin holds every transaction after
      # position (§7.6: pruning may have gone past a peer that joined or fell
      # behind since). This node's own: the peer can't get them from anyone
      # else, refused (an alert); another origin's: left to the other nodes.
      def complete_after?(origin, position)
        pruned = @local.select_value("SELECT seq FROM #{SCHEMA}.vs_pruned WHERE origin = #{origin.to_i}")
        return true if pruned.nil? || pruned.to_i <= position
        return false unless origin.to_i == me[:origin]
        raise Refused.new('pruned', "peer #{@peer_origin}: paused: it lacks this node's transactions up to #{pruned.to_i}, pruned here " \
                                    "(it has #{position}): copy a live node and rejoin it")
      end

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
        unless %w[ok resume].include?(result['status'])
          # (a column renamed or dropped here since this sender read its
          # names: read again for the next try)
          # (a column's type changed here: its type again, for large values)
          if result['status'] == 'paused'
            @names.clear
            @types = nil
          end
          raise Refused.new(result['status'], "peer #{@peer_origin}: #{result['status']} #{result['reason']}".strip)
        end
        @staging = result['staging'] if result['staging']
        result
      end

      # A hello's measurement of the peer's clock (§5.3), [against this host's,
      # round trip], kept unless the round trip was too slow to tell. (Only
      # hellos: a quick call reads it halfway, within half the round trip; an
      # apply reads it after its work, and a link slowed since the last
      # hello would be taken for the clock. A busy sender says hello every
      # minute still.)
      def clock!(clock)
        return unless clock && @local_clock && clock[1] <= Clock::MAX_RTT_MS
        @clock_offset = clock[0] - @local_clock
        Clock.record!(@local, @peer_origin, @clock_offset, clock[1])
      end

      # How much of origin's transaction seq the peer already holds (parts).
      def received(origin, seq)
        entry = @staging[origin.to_s]
        entry && entry['seq'].to_i == seq.to_i ? entry['received'].to_i : 0
      end

      # A large transaction, alone, in parts (§7.4): from what the peer already
      # holds, until it has it all. Counted in its origin's places (each
      # change's k, the same on every node), not in this log's rows: a
      # relayed copy lacks the changes its sender left out (their rows gone
      # since), and resuming another sender's parts by this log's count
      # skipped what the peer lacked (found by the soak: 68 rows never
      # arrived); its last part ends at the transaction's size, though the
      # copy's last changes are gone (it could never end it before).
      def send_large(tx)
        origin, seq, xid, at, size, splittable = tx
        size = size.to_i
        start = received(origin, seq)
        after = known_position(origin)
        while start < size
          rows = @local.exec_params(<<~SQL, [ origin, xid, start, @part ]).values
            WITH c AS (
              SELECT c.n, c.tbl, c.id, c.op, c.v, c.b, c.cols, c.vals,
                     -- (its place as received; the origin's own, and a copy from an older sender: its order here)
                     CASE WHEN bool_and(c.k IS NOT NULL) OVER () THEN c.k ELSE (row_number() OVER (ORDER BY c.n))::int - 1 END AS k
              FROM #{SCHEMA}.vs_changes c WHERE c.origin = $1 AND c.xid = $2::xid8
            )
            SELECT c.k, t.name, c.id, c.op, c.v, c.b, c.cols, #{RAW_VALS % 'c.vals'} FROM c JOIN #{SCHEMA}.vs_tables t ON t.num = c.tbl
            WHERE c.k >= $3 ORDER BY c.k LIMIT $4
          SQL
          # (the last part: to the end, whatever this copy lacks of it)
          count = rows.size == @part ? rows.last.first.to_i + 1 - start : size - start
          blobs = []
          @gone = gone(rows.map { |row| row[1] })
          changes = rows.filter_map { |k, table, id, op, v, b, cols, vals| change(table, id, op, v, b, cols, vals, blobs)&.merge('k' => k.to_i) }
          part = { 'origin' => origin.to_i, 'seq' => seq.to_i, 'xid' => xid, 'at' => at, 'size' => size, 'splittable' => splittable == 't',
                   'after' => after, 'part' => { 'at' => start, 'count' => count }, 'changes' => changes }
          result = apply({ 'txs' => [ part ] }, blobs)
          record!(result['positions'])
          if result['status'] == 'resume'
            # the peer holds a different amount (a retry, or another sender's parts)
            return if result.dig('positions', origin.to_s).to_i >= seq.to_i
            start = received(origin, seq)
            next
          end
          start += count
        end
      end

      # Whole transactions, within the batch limits (at least one).
      def build(origin, txs, after:)
        xids = txs.map { |row| row[2] }
        changes = @local.exec_params(<<~SQL, [ origin, PG::TextEncoder::Array.new.encode(xids) ]).values.group_by(&:first)
          SELECT c.xid::text, t.name, c.id, c.op, c.v, c.b, c.cols, #{RAW_VALS % 'c.vals'}
          FROM #{SCHEMA}.vs_changes c JOIN #{SCHEMA}.vs_tables t ON t.num = c.tbl
          WHERE c.origin = $1 AND c.xid = ANY($2::xid8[]) ORDER BY c.xid, c.n
        SQL
        out = []
        blobs = []
        size = 0
        total = 0
        @gone = gone(changes.values.flatten(1).map { |row| row[1] })
        txs.each do |origin, seq, xid, at, tx_size, splittable|
          rows = changes.fetch(xid, [])
          break if out.any? && (total + rows.size > BATCH_CHANGES || size > BATCH_BYTES)
          list = rows.filter_map { |_, table, id, op, v, b, cols, vals| change(table, id, op, v, b, cols, vals, blobs) }
          size += list.sum { |c| c.to_s.bytesize }
          total += rows.size
          out << { 'origin' => origin.to_i, 'seq' => seq.to_i, 'xid' => xid, 'at' => at, 'size' => tx_size.to_i, 'splittable' => splittable == 't',
                   'after' => after.to_i, 'changes' => list }
          after = seq
        end
        size += blobs.sum(&:bytesize)
        [ { 'txs' => out }, blobs, out.size ]
      end

      # One change for the batch, or nil when it has nothing left to say (its
      # row is gone, so the delete that follows says it).
      # (a table dropped here since: nothing; dropped on every node, as its
      # migration does: a change still in the log stopped this sender for
      # good, every later change behind it; found probing drops)
      def change(table, id, op, v, b, cols, vals, blobs)
        return nil if @gone&.include?(table)
        entry = { 't' => table, 'id' => id, 'op' => op, 'v' => v.to_i, 'b' => b&.to_i }
        small = raw_values(vals)
        if op == 'D'
          entry['vals'] = small.slice('~') if small.key?('~')
          entry['unique'] = small['unique'] if small.key?('unique') # a settled value's loser: why (§10)
          return entry
        end
        names = names(table)
        # column numbers to names; '^N' (a parent's life, §9.5) to '^name'; '~' (the
        # row's latest version the writer had seen, §9.7) as it is; a column
        # dropped since, left out (every insert names every column: a node's
        # insert before its own migration dropped one stopped this sender for
        # good, as did a peer's while a node was away; found probing drops)
        entry['vals'] = small.each_with_object({}) do |(key, value), out|
          name = if key == '~' then key
                 elsif key.start_with?('^') then names[key[1..].to_i]&.then { |n| "^#{n}" }
                 else names[key.to_i]
                 end
          out[name] = value if name
        end
        large = PG::TextDecoder::Array.new.decode(cols).map(&:to_i) - small.keys.reject { |key| key.start_with?('^', '~') }.map(&:to_i)
        large_names = large.filter_map { |attnum| names[attnum] }
        return entry if large_names.empty?
        row = read_large(table, id, large_names)
        unless row
          # a change held here (relayed before its row arrived): its values are
          # in vs_held; otherwise the row was deleted since, and the delete is in the log
          held = @local.exec_params("SELECT #{RAW_VALS % 'vals'} FROM #{SCHEMA}.vs_held WHERE tbl = $1 AND id = $2 AND v = $3 LIMIT 1", [ table, id, v ]).values.dig(0, 0)
          return nil unless held
          entry['vals'] = raw_values(held).reject { |key, _| key.start_with?('^', '~') }.merge(entry['vals'])
          return entry
        end
        sync = JSON.parse(row.shift || '{}')
        # another life of the row (deleted and restored since): this change's
        # life is over, its delete is in the log, and the restore carries its own
        return nil unless sync['_'].to_i == (op == 'I' ? v : b).to_i
        refs = {}
        large_names.zip(row).each do |name, bytes|
          version = sync[name]
          version = version.values.map(&:to_i).max if version.is_a?(Hash) # a merged jsonb column's keys (§9.3)
          current = (version || sync['_']).to_i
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

      # A change's values as {key => each value's own JSON text}, from
      # RAW_VALS, sent on as written (JSON::Fragment): decoded into Ruby
      # objects and encoded again, every number with a decimal point passed
      # through a Float (a numeric's digits past ~15 and its scale lost; a
      # jsonb number's text changed, so the consistency check's hashes differed)
      def raw_values(text)
        return {} unless text
        JSON.parse(text).transform_values { |json| JSON::Fragment.new(json) }
      end

      def read_large(table, id, columns)
        types = column_types(table)
        types = (@types[table] = nil) || column_types(table) if columns.any? { |name| !types.key?(name) } # (a column added since)
        selects = columns.map do |name|
          q = @local.quote_column_name(name)
          types[name] == 'bytea' ? q : "convert_to(#{q}::text, 'UTF8')"
        end
        result = @local.exec_params("SELECT __vs_sync__::text, #{selects.join(', ')} FROM #{table} WHERE id = $1", [ id ])
        result.ntuples.zero? ? nil : result.values.first
      end

      # attnum -> name, nil for a column dropped since (its values not sent).
      # Read again, whole, when a change names a number it lacks (a column
      # added by a migration while the replicator runs, or one dropped), and
      # once a delivery is paused (a column renamed or dropped: the old name
      # sent, which the peer doesn't know)
      def names(table)
        @names[table] ||= Hash.new do |cache, attnum|
          fresh = @local.select_rows(<<~SQL).to_h { |num, name| [ num.to_i, name ] }
            SELECT attnum, attname FROM pg_attribute WHERE attrelid = #{@local.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped
          SQL
          cache.clear # (renamed since: the new names; not a new hash, that drops this block)
          fresh.each { |num, name| cache[num] = name }
          cache[attnum] = nil unless fresh.key?(attnum) # (dropped: numbers are never reused)
          fresh[attnum]
        end
      end

      # Of the tables named, those dropped here (their vs_tables rows kept)
      def gone(tables)
        tables = tables.uniq
        return [] if tables.empty?
        @local.select_values("SELECT t FROM unnest(#{@local.quote(PG::TextEncoder::Array.new.encode(tables))}::text[]) t WHERE to_regclass(t) IS NULL")
      end

      def column_types(table)
        (@types ||= {})[table] ||= @local.select_rows(<<~SQL).to_h
          SELECT attname, format_type(atttypid, NULL) FROM pg_attribute WHERE attrelid = #{@local.quote(table)}::regclass AND attnum > 0 AND NOT attisdropped
        SQL
      end
    end
  end
end
