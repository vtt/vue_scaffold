# Claiming unique values from every live node before saving (§10).
#
#   claims = Claims.new(local, peers)          # local: this node's connection (the
#                                              # save's own, so its claims go with
#                                              # its transaction); peers: [[origin, conn]]
#   claims.claim(table, id, row)               # => Claims::Result
#
# Every live node must grant every key the row sets (the keys come from the
# database: vs_keys). A node that doesn't answer within TIMEOUT counts as down
# for this claim: a down node serves no one, so it can't be saving the same
# value. A value taken somewhere fails at once; two claims for one value at
# the same moment are withdrawn and retried after a short random pause, until
# LIMIT.
module VueScaffold
  module Replication
    class Claims
      TIMEOUT = 2
      LIMIT = 5

      Result = Struct.new(:status, :index, :key, :node, :wanted, keyword_init: true) do
        def ok? = status == :ok
      end

      def initialize(local, peers, timeout: TIMEOUT, limit: LIMIT)
        @local = local
        @peers = peers
        @timeout = timeout
        @limit = limit
      end

      def me = (@me ||= Node.state(@local))

      # The keys the row needs claimed (claimed indexes only): {index => key}.
      def keys(table, row)
        num = @local.select_value("SELECT num FROM #{SCHEMA}.vs_tables WHERE name = #{@local.quote(table)}")
        return {} unless num
        JSON.parse(@local.select_value("SELECT #{SCHEMA}.vs_keys(#{num.to_i}::smallint, #{@local.quote(JSON.generate(row))}::jsonb)") || '{}')
      end

      # Claims what row (the record's attributes as stored) sets that old (its
      # attributes before, nil for a new record) didn't.
      def claim(table, id, row, old = nil)
        # not a node yet (replication.yml there, init not run: the first node's
        # seed): its writes are plain, unlogged (vs_tx), nothing to claim
        return Result.new(status: :ok) unless me
        wanted = keys(table, row)
        wanted = wanted.reject { |idx, key| old && keys(table, old)[idx] == key } if old
        return Result.new(status: :ok) if wanted.empty?
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @limit
        clock = @local.select_value("SELECT #{SCHEMA}.vs_now() | #{me[:origin]}").to_i
        loop do
          answers = round(table, id, wanted, clock)
          if (taken = answers.find { |_, a| a[:status] == 'taken' })
            withdraw(id, wanted, answers)
            return Result.new(status: :taken, index: taken[1][:index], key: taken[1][:key], node: taken[0])
          end
          return Result.new(status: :ok, wanted: wanted) if answers.all? { |_, a| %w[granted down].include?(a[:status]) }
          # another record's claim got some nodes first: both withdraw and retry
          withdraw(id, wanted, answers)
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            return Result.new(status: :busy)
          end
          sleep(0.05 + rand * 0.25)
        end
      end

      # An any-node job (§14.3): granted by a majority of the cluster's total
      # active nodes (total, this one included), so only one side of a split can
      # run it; otherwise withdrawn. True when this node may run it.
      def claim_job(table, id, total)
        wanted = { Schema::JOB_CLAIMS => [ id ] }
        clock = @local.select_value("SELECT #{SCHEMA}.vs_now() | #{me[:origin]}").to_i
        answers = round(table, id, wanted, clock)
        return true if answers.count { |_, a| a[:status] == 'granted' } * 2 > total
        withdraw(id, wanted, answers)
        false
      end

      # Withdraws a record's claims everywhere (a save that failed or rolled back).
      def withdraw_all(id, wanted)
        return unless me
        withdraw(id, wanted, ([ [ me[:origin], @local ] ] + @peers).to_h { |origin, _| [ origin, { status: 'granted' } ] })
      end

      STALE = 60

      # Frees claims left behind (§10), older than STALE seconds: this node's
      # own whose save never happened (its withdraw lost), and other nodes'
      # whose record doesn't exist there (the claimant crashed before saving).
      # A claimant that can't be reached keeps its claims: refusing a value for
      # a while is safer than allowing it twice. peers: {origin => conn}.
      def self.cleanup!(local, peers)
        me = Node.state(local) or return 0
        stale = local.select_rows(<<~SQL)
          SELECT idx, key, record_id, tbl, node FROM #{SCHEMA}.vs_claims WHERE created_at < now() - interval '#{STALE} seconds'
        SQL
        stale.count do |idx, key, record, table, node|
          if idx == Schema::JOB_CLAIMS
            # a job's claim (§14.3): kept until the job has ended here, or the
            # claimant says it never started it (crashed between its claim and
            # its start); kept while the claimant can't be asked. Dropped
            # because the row here wasn't running, a node still behind (the
            # job's running not arrived) let a second node claim it.
            state = local.select_value("SELECT state FROM #{SCHEMA}.vs_jobs WHERE id = #{local.quote(record)}")
            next false if state == 'running'
            unless %w[done failed skipped].include?(state) || Node.peers(local).none? { |origin, _, _| origin == node.to_i } && node.to_i != me[:origin] # (its claimant removed)
              theirs = if node.to_i == me[:origin] then state || 'none'
                       elsif (conn = peers[node.to_i])
                         conn.exec_params("SELECT coalesce((SELECT state FROM #{SCHEMA}.vs_jobs WHERE id = $1::uuid), 'none')", [ record ]).getvalue(0, 0)
                       end
              next false unless %w[none pending].include?(theirs) # (nil: the claimant out of reach)
            end
            local.exec_params("DELETE FROM #{SCHEMA}.vs_claims WHERE idx = $1 AND key = $2 AND record_id = $3::uuid", [ idx, key, record ])
            next true
          end
          exists = if node.to_i == me[:origin]
                     local.select_value("SELECT #{SCHEMA}.vs_record_exists(#{local.quote(table)}, #{local.quote(record)})")
                   elsif (conn = peers[node.to_i])
                     conn.exec_params("SELECT #{SCHEMA}.vs_record_exists($1, $2::uuid)", [ table, record ]).getvalue(0, 0)
                   end
          next false if exists.nil? || [ true, 't', 'true' ].include?(exists) # unreachable, or its row is on its way
          local.exec_params("DELETE FROM #{SCHEMA}.vs_claims WHERE idx = $1 AND key = $2 AND record_id = $3::uuid", [ idx, key, record ])
          true
        rescue PG::Error
          false
        end
      end

      # Has everything a split or an outage could hold back arrived (§11.3)?
      # Every active node answers, nothing of this node's is unacknowledged by
      # any of them, nothing of theirs is missing here. peers: {origin => conn}
      # (a missing or failing connection: not settled).
      def self.settled?(local, peers)
        me = Node.state(local) or return true
        head = local.select_value("SELECT max(seq) FROM #{SCHEMA}.vs_transactions WHERE origin = #{me[:origin]}").to_i
        Node.peers(local).all? do |origin, _, _|
          conn = peers[origin] or next false
          hello = JSON.parse(conn.exec_params("SELECT #{SCHEMA}.vs_hello($1::uuid, $2::smallint, $3::bigint)", [ me[:epoch], me[:origin], head ]).getvalue(0, 0))
          next false unless hello['status'] == 'active'
          ours = local.select_value("SELECT seq FROM #{SCHEMA}.vs_positions WHERE origin = #{origin}").to_i
          hello.dig('positions', me[:origin].to_s).to_i >= head && ours >= hello['head'].to_i
        rescue PG::Error, Timeout::Error
          false
        end
      end

      private

      # One request to each node, all keys together, in parallel; this node's
      # own grant first, on the save's connection.
      def round(table, id, wanted, clock)
        answers = { me[:origin] => grant(@local, table, id, wanted, clock) }
        threads = @peers.map do |origin, conn|
          Thread.new do
            Thread.current.report_on_exception = false
            [ origin, Timeout.timeout(@timeout) { grant(conn, table, id, wanted, clock) } ]
          rescue StandardError # (any failure asking it, a bug included: that node counts as down, never the claim's caller failing)
            conn.pg.cancel rescue nil
            [ origin, { status: 'down' } ]
          end
        end
        threads.each { |t| answers.store(*t.value) }
        answers
      end

      def grant(conn, table, id, wanted, clock)
        wanted.each do |idx, key|
          status = conn.exec_params("SELECT #{SCHEMA}.vs_claim_grant($1, $2, $3::jsonb, $4::uuid, $5::smallint, $6::bigint)",
                                    [ table, idx, JSON.generate(key), id, me[:origin], clock ]).getvalue(0, 0)
          return { status: status, index: idx, key: key } unless status == 'granted'
        end
        { status: 'granted' }
      end

      # This node's on the save's connection; the peers' in parallel, each
      # within the timeout as a grant is: a peer gone silent mid-call (its
      # reply lost) must not hold the save (found by the soak test: a withdraw
      # waited for ever). Unreachable or too slow: its grant is freed by the
      # crashed-claimant check.
      def withdraw(id, wanted, answers)
        ask = lambda do |conn|
          wanted.each do |idx, key|
            conn.exec_params("SELECT #{SCHEMA}.vs_claim_release($1, $2::jsonb, $3::uuid, $4::smallint)", [ idx, JSON.generate(key), id, me[:origin] ])
          end
        end
        begin
          ask.call(@local) unless answers.dig(me[:origin], :status) == 'down'
        rescue PG::Error
          nil
        end
        @peers.reject { |origin, _| answers.dig(origin, :status) == 'down' }.map do |_, conn|
          Thread.new do
            Thread.current.report_on_exception = false
            Timeout.timeout(@timeout) { ask.call(conn) }
          rescue StandardError # (as above: the others still asked)
            conn.pg.cancel rescue nil
          end
        end.each(&:join)
      end
    end
  end
end
