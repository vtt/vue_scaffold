# The consistency check (§15): are this node's replicated tables the same as
# a peer's? Replication converging is what the tests show; this checks it
# happened, on the real databases, and finds rows that differ (a bug, a write
# that bypassed capture) before anyone else does.
#
# For each table, over the columns both nodes replicate (local columns left
# out; __vs_sync__, the versions, included):
#   1. both nodes hash their rows into buckets (the id's last 3 hex digits:
#      4,096 buckets), compared;
#   2. the rows of differing buckets, hashed one by one, compared;
#   3. replication given time to deliver what was on its way (both nodes at
#      least where either was once the scan ended: every row it read was
#      committed by then, one made during the scan too), then
#   4. the rows that differed compared again: still different and unchanged
#      on both nodes, a mismatch; changed meanwhile, busy (checked next time).
#
# Each node checks the peers after it (by origin), once a day at check_at
# (replication.yml, default 03:30; false: never), from the replicator; or
# bin/rails vue_scaffold:replication:check. Results: admin.vs_checks (the
# Checks page); a mismatch or a failed check raises an alert.
module VueScaffold
  module Replication
    module Consistency
      module_function

      WIDTH = 3            # bucket: the id's last 3 hex digits
      WIDE = 4             # tables over WIDE_ROWS rows: 4 (65,536 buckets)
      WIDE_ROWS = 20_000_000
      BUCKETS_PER_CALL = 64
      IDS_PER_CALL = 2_000
      SETTLE = 300         # seconds to wait for in-flight changes
      SAMPLE = 100         # mismatches kept in the detail

      # Checks this node against `peers` ([origin, node, conninfo]; default:
      # the active peers after this one). connect: conninfo -> Sql. settle:
      # waits for in-flight changes (default: the positions, SETTLE seconds).
      # Returns the vs_checks rows' ids.
      def check!(local, peers: nil, connect: nil, settle: nil, tables: nil, logger: nil)
        me = Node.state(local) or raise 'not a node'
        peers ||= Node.peers(local).select { |origin, _, info| origin > me[:origin] && info }
        connect ||= ->(info) { Sql.peer(info, Replication.settings&.peer_credentials, statement_timeout: 1800, deadline: 1900) }
        cache = {}
        peers.map do |origin, node, info|
          id = local.select_value("INSERT INTO #{SCHEMA}.vs_checks (peer) VALUES (#{local.quote(node)}) RETURNING id")
          begin
            remote = connect.call(info)
            result = compare(local, remote, me, origin, tables: tables, cache: cache, settle: settle)
            finish(local, id, result)
            logger&.info("[vs-check] #{node}: #{result[:state]}, #{result[:rows]} rows in #{result[:tables]} tables, #{result[:mismatches].size} mismatch(es), #{result[:busy]} busy")
          rescue PG::ConnectionBad => e # (down: its "not answering" alert says so; checked when it's back)
            local.execute("UPDATE #{SCHEMA}.vs_checks SET state = 'unreachable', error = #{local.quote(e.message.lines.first.to_s.strip[0, 500])}, finished_at = now() WHERE id = #{local.quote(id)}")
            logger&.info("[vs-check] #{node}: unreachable")
          rescue StandardError => e
            local.execute("UPDATE #{SCHEMA}.vs_checks SET state = 'failed', error = #{local.quote(e.message.lines.first.to_s.strip[0, 500])}, finished_at = now() WHERE id = #{local.quote(id)}")
            logger&.info("[vs-check] #{node}: failed: #{e.message.lines.first&.strip}")
          ensure
            remote&.close
          end
          id
        end
      end

      def compare(local, remote, me, peer_origin, tables:, cache:, settle:)
        epoch = me[:epoch]
        positions(local, remote, me, peer_origin) # (the peer active, else raised: unreachable)
        differing_settings = settings_differences(local, remote)
        # a table dropped here, its row still in vs_tables (kept: the log and
        # tombstones still name its number), isn't compared: it failed every
        # check (found on the vpn app, three tables dropped by hand); dropped
        # there only, skipped below as not replicated there
        names = tables || local.select_values("SELECT name FROM #{SCHEMA}.vs_tables WHERE to_regclass(name) IS NOT NULL ORDER BY name")
        suspects = {}
        rows = 0
        names.each do |table|
          ours = columns(local, epoch, table)
          theirs = (columns(remote, epoch, table) rescue nil) or next # (not replicated there yet: a deploy under way)
          cols = (ours & theirs).sort
          width = local.select_value("SELECT reltuples FROM pg_class WHERE oid = #{local.quote(table)}::regclass").to_f > WIDE_ROWS ? WIDE : WIDTH
          here = cache[[ table, cols, width ]] ||= buckets(local, epoch, table, cols, width)
          there = buckets(remote, epoch, table, cols, width)
          rows += here.values.sum(&:first)
          differing = (here.keys | there.keys).reject { |b| here[b] == there[b] }
          next if differing.empty?
          a = bucket_rows(local, epoch, table, cols, width, differing)
          b = bucket_rows(remote, epoch, table, cols, width, differing)
          ids = (a.keys | b.keys).reject { |i| a[i]&.first == b[i]&.first }
          suspects[table] = { cols: cols, rows: ids.to_h { |i| [ i, [ a[i]&.last, b[i]&.last ] ] } } if ids.any?
        end
        result = { tables: names.size, rows: rows, mismatches: [], busy: 0, state: 'ok', settings: differing_settings }
        return result if suspects.empty?
        # (where the nodes are now, not when the check began: a row committed
        # during the scan was read on one node, perhaps not delivered to the
        # other yet; found in production, admin.vs_jobs' short-lived rows)
        scanned = positions(local, remote, me, peer_origin)
        settled = settle ? settle.call : wait(local, remote, me, peer_origin, scanned)
        suspects.each do |table, s|
          s[:rows].keys.each_slice(IDS_PER_CALL) do |ids|
            a = id_rows(local, epoch, table, s[:cols], ids)
            b = id_rows(remote, epoch, table, s[:cols], ids)
            ids.each do |i|
              next if a[i]&.dig(0) == b[i]&.dig(0)
              if [ a[i]&.dig(1), b[i]&.dig(1) ] != s[:rows][i]
                result[:busy] += 1
                next
              end
              result[:mismatches] << mismatch(table, i, a[i], b[i])
            end
          end
        end
        result[:state] = if result[:mismatches].any? then settled ? 'mismatch' : 'unsettled'
                         else 'ok' end
        result
      end

      # SETTINGS (vs_table_settings) => the declaration that sets it (Declarations)
      SETTINGS = { 'local_columns' => 'vs_local_columns', 'unique_opt_out' => 'vs_unique_after_the_fact', 'groups' => 'vs_column_group',
                   'merge_columns' => 'vs_jsonb_whole' }.freeze

      # The replicated tables' settings that differ from the peer's:
      # [{table, setting, here, there}] (setting: its declaration's name;
      # "replicated": a table replicated on one node only, vs_local_table).
      # Nodes must agree: one claiming a value another takes unclaimed, or
      # replicating a column another keeps local, splits them apart. A peer
      # without vs_table_settings (an older version, mid-deploy): [].
      def settings_differences(local, remote)
        read = ->(conn) { conn.select_rows("SELECT * FROM #{SCHEMA}.vs_table_settings()").to_h { |name, *values| [ name, SETTINGS.keys.zip(values).to_h ] } }
        here = read.(local)
        there = begin
          read.(remote)
        rescue PG::UndefinedFunction, PG::InsufficientPrivilege
          return []
        end
        (here.keys | there.keys).sort.flat_map do |table|
          next [ { 'table' => table, 'setting' => 'replicated', 'here' => here.key?(table), 'there' => there.key?(table) } ] unless here[table] && there[table]
          SETTINGS.filter_map do |column, setting|
            a = decode(here[table][column], column)
            b = decode(there[table][column], column)
            { 'table' => table, 'setting' => setting, 'here' => a, 'there' => b } unless a == b
          end
        end
      end

      def decode(value, column)
        return JSON.parse(value.to_s.presence || '[]').map(&:sort).sort if column == 'groups' # (sets: a node attached before groups were ordered, or in another order, agrees)
        value.is_a?(Array) ? value : PG::TextDecoder::Array.new.decode(value.to_s)
      end

      # one line of a settings difference
      def describe_setting(d)
        return "#{d['table']} replicated #{d['here'] ? 'here, not there' : 'there, not here'} (vs_local_table)" if d['setting'] == 'replicated'
        show = ->(v) { v.empty? ? 'none' : v.map { |x| x.is_a?(Array) ? "[#{x.join(', ')}]" : x }.join(', ') }
        "#{d['table']} #{d['setting']}: here #{show[d['here']]}; there #{show[d['there']]}"
      end

      def mismatch(table, id, a, b)
        kind = if a.nil? then 'missing_here' elsif b.nil? then 'missing_there' else 'differs' end
        columns = kind == 'differs' ? (a[2].keys | b[2].keys).reject { |k| a[2][k] == b[2][k] }.sort : []
        { 'table' => table, 'id' => id, 'kind' => kind, 'columns' => columns }
      end

      def columns(conn, epoch, table)
        PG::TextDecoder::Array.new.decode(conn.select_value("SELECT #{SCHEMA}.vs_check_columns(#{conn.quote(epoch)}, #{conn.quote(table)})"))
      end

      # {bucket => [count, xor]}
      def buckets(conn, epoch, table, cols, width)
        conn.select_rows("SELECT bucket, n, h FROM #{SCHEMA}.vs_check_buckets(#{conn.quote(epoch)}, #{conn.quote(table)}, #{array(conn, cols)}, #{width})")
            .to_h { |bucket, n, h| [ bucket, [ n.to_i, h.to_i ] ] }
      end

      # {id => [hash, version]}
      def bucket_rows(conn, epoch, table, cols, width, buckets)
        buckets.each_slice(BUCKETS_PER_CALL).each_with_object({}) do |slice, rows|
          conn.select_rows("SELECT id, h, v FROM #{SCHEMA}.vs_check_rows(#{conn.quote(epoch)}, #{conn.quote(table)}, #{array(conn, cols)}, #{width}, #{array(conn, slice)}, NULL)")
              .each { |id, h, v| rows[id] = [ h, v&.to_i ] }
        end
      end

      # {id => [hash, version, values]}
      def id_rows(conn, epoch, table, cols, ids)
        conn.select_rows("SELECT id, h, v, r FROM #{SCHEMA}.vs_check_rows(#{conn.quote(epoch)}, #{conn.quote(table)}, #{array(conn, cols)}, 0, NULL, #{array(conn, ids)}::uuid[])")
            .to_h { |id, h, v, r| [ id, [ h, v&.to_i, JSON.parse(r) ] ] }
      end

      def array(conn, values) = "ARRAY[#{values.map { |v| conn.quote(v) }.join(', ')}]::text[]"

      # {origin => seq} as each node has applied (its own: its head)
      def positions(local, remote, me, peer_origin)
        mine = JSON.parse(local.select_value("SELECT #{SCHEMA}.vs_positions_json()")).transform_keys(&:to_i)
        mine[me[:origin]] = local.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{me[:origin]}").to_i
        hello = JSON.parse(remote.select_value("SELECT #{SCHEMA}.vs_hello(#{remote.quote(me[:epoch])}, #{me[:origin]}::smallint, #{mine[me[:origin]]})"))
        raise "#{hello['node'] || 'the peer'} is #{hello['status']}" unless hello['status'] == 'active'
        theirs = hello['positions'].transform_keys(&:to_i)
        theirs[peer_origin] = hello['head'].to_i
        [ mine, theirs ]
      end

      # Until both nodes have what either had at `since` (positions: the
      # scan's end); false if they didn't within SETTLE seconds.
      def wait(local, remote, me, peer_origin, since)
        target = since.inject { |a, b| a.merge(b) { |_, x, y| [ x, y ].max } }
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SETTLE
        loop do
          now = positions(local, remote, me, peer_origin)
          return true if now.all? { |pos| target.all? { |origin, seq| pos.fetch(origin, 0) >= seq } }
          return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep 2
        end
      end

      def finish(conn, id, result)
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_checks SET state = #{conn.quote(result[:state])}, tables = #{result[:tables]}, rows = #{result[:rows]},
            mismatches = #{result[:mismatches].size}, busy = #{result[:busy]},
            detail = #{conn.quote(JSON.generate(result[:mismatches].first(SAMPLE)))}, settings = #{conn.quote(JSON.generate(result[:settings] || []))}, finished_at = now()
          WHERE id = #{conn.quote(id)}
        SQL
        conn.execute("DELETE FROM #{SCHEMA}.vs_checks WHERE started_at < now() - interval '90 days'")
      end

      # From the replicator, every poll: today's check, in a thread of its
      # own, when it's past check_at and none started in the last 20 hours.
      def run_if_due!(local_conninfo, logger: nil, now: Time.now)
        at = Replication.settings&.check_at
        return if at == false || @thread&.alive?
        hour, minute = (at || '03:30').split(':').map(&:to_i)
        return if now.hour * 60 + now.min < hour * 60 + minute
        conn = Sql.connect(local_conninfo)
        begin
          me = Node.state(conn)
          return unless me && me[:state] == 'active'
          return if conn.select_value("SELECT 1 FROM #{SCHEMA}.vs_checks WHERE started_at > now() - interval '20 hours' AND state <> 'unreachable'")
          return if Node.peers(conn).none? { |origin, _, info| origin > me[:origin] && info }
        ensure
          conn.close
        end
        @thread = Thread.new do
          check_conn = Sql.connect(local_conninfo)
          check!(check_conn, logger: logger)
        rescue StandardError => e
          logger&.info("[vs-check] #{e.class}: #{e.message.lines.first&.strip}")
        ensure
          check_conn&.close
        end
      end
    end
  end
end
