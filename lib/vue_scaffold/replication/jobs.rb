# Replicated jobs (§14): the app's job backend (skiplock, Solid Queue, ...) is
# used as it is and stays local; jobs that must run once for the whole cluster
# live in admin.vs_jobs (replicated), and the replicator hands each to one
# node's backend.
#
#   class CrmSyncJob < ApplicationJob
#     vs_replicated owner: :fsn       # on that node only (default: replication.yml jobs.owner)
#   end
#   class RebuildIndexJob < ApplicationJob
#     vs_replicated :any              # once, on whichever node claims it (a majority)
#     vs_cron '*/15 * * * *'          # once per slot for the whole cluster
#   end
#   class PurgeJob < ApplicationJob
#     vs_cluster_cron '11 0 * * *'    # the same, and without replication the backend's cron (CRON)
#   end
#
# Replication off: they're ordinary jobs.
module VueScaffold
  module Replication
    module Jobs
      module_function

      ATTEMPTS = 5

      # What vs_replicated sets as a job class's adapter: perform_later writes
      # the job to admin.vs_jobs; the replicator dispatches it (Jobs.tick!).
      class Adapter
        def initialize(kind, owner) = (@kind, @owner = kind, owner)

        def enqueue(job) = enqueue_at(job, nil)

        def enqueue_at(job, timestamp)
          # replication off: an ordinary job, on the app's own adapter
          return (timestamp ? ActiveJob::Base.queue_adapter.enqueue_at(job, timestamp) : ActiveJob::Base.queue_adapter.enqueue(job)) unless Replication.enabled?
          owner = @kind == :owner ? (@owner || Replication.settings&.jobs_owner || Replication.settings&.node).to_s : nil
          ActiveRecord::Base.connection.exec_query(<<~SQL, 'vs_jobs', [ job.job_id, job.class.name, JSON.generate(job.serialize), @kind.to_s, owner, timestamp && Time.at(timestamp).utc ])
            INSERT INTO #{SCHEMA}.vs_jobs (id, job_class, data, kind, owner, scheduled_at) VALUES ($1, $2, $3::jsonb, $4, $5, $6)
            ON CONFLICT (id) DO UPDATE SET data = EXCLUDED.data, state = 'pending', node = NULL, scheduled_at = EXCLUDED.scheduled_at
          SQL
          job
        end

        def enqueue_after_transaction_commit? = false
      end

      # Declarations for job classes (ActiveJob::Base includes them).
      module Declarations
        extend ActiveSupport::Concern

        class_methods do
          def vs_replicated(kind = :owner, owner: nil)
            kind = owner ? :owner : kind.to_sym
            raise ArgumentError, "vs_replicated: :owner or :any, not #{kind.inspect}" unless %i[owner any].include?(kind)
            @vs_replicated = [ kind, owner&.to_s ]
            self.queue_adapter = Adapter.new(kind, owner&.to_s)
          end

          # [kind, owner] of a replicated job class, or nil
          def vs_replicated_as = @vs_replicated

          # Once per slot for the whole cluster (§14.4); a replicated job (any
          # node, unless declared otherwise).
          def vs_cron(expression)
            vs_replicated(:any) unless @vs_replicated
            @vs_cron = Cron.new(expression)
          end

          # A schedule for the whole site (§14.4): with replication, once per
          # slot for the cluster (vs_cron); without, the backend's own cron
          # (skiplock's CRON). For work on replicated rows: on every node at
          # once, each node's deletes reached the others while theirs ran,
          # and the two deadlocked (VueScaffold::SessionsCleanupJob).
          # Replication is looked at when the class loads (CRON, read by the
          # backend when it starts) and again at each tick (the slot).
          def vs_cluster_cron(expression)
            vs_replicated(:any) unless @vs_replicated # (replication off: the adapter hands it to the app's backend)
            @vs_cluster_cron = Cron.new(expression)
            const_set(:CRON, expression) unless Replication.enabled? || const_defined?(:CRON, false)
          end

          def vs_cron_schedule = @vs_cron || (@vs_cluster_cron if Replication.enabled?)
        end
      end

      # Runs a replicated job on the node that dispatched it, through the
      # app's own backend (retries and a crash are its business).
      class RunJob < ActiveJob::Base
        def perform(vs_job_id)
          conn = ActiveRecord::Base.connection
          row = conn.select_one("SELECT data, state, node FROM #{SCHEMA}.vs_jobs WHERE id = #{conn.quote(vs_job_id)}")
          # running here only: a new node's database is a copy of another's,
          # its backend's queue too, with RunJobs of the jobs that one took
          return unless row && row['state'] == 'running' && row['node'] == Node.state(conn)&.dig(:node)
          begin
            ActiveJob::Base.execute(JSON.parse(row['data']))
          rescue StandardError => e
            attempts = conn.select_value("UPDATE #{SCHEMA}.vs_jobs SET attempts = attempts + 1, error = #{conn.quote(e.message.to_s[0, 500])} WHERE id = #{conn.quote(vs_job_id)} RETURNING attempts").to_i
            raise if attempts < ATTEMPTS # the backend retries it here
            Jobs.finish(vs_job_id, 'failed')
            return
          end
          # (a job's own retry_on queued it again: then it's pending, and stays so)
          Jobs.finish(vs_job_id, 'done')
        end
      end

      def finish(id, state)
        conn = ActiveRecord::Base.connection
        conn.execute("UPDATE #{SCHEMA}.vs_jobs SET state = #{conn.quote(state)}, finished_at = now() WHERE id = #{conn.quote(id)} AND state = 'running'")
        release(conn, id)
      end

      # This node's own claim on the job, withdrawn. The others' stay until
      # the job's end arrives there by replication (vs_apply drops them, and
      # from then on vs_claim_grant refuses it), or the stale-claim check
      # finds the claimant never started it (Claims.cleanup!). Withdrawn
      # everywhere at once, a node whose row was still pending (the job's
      # running and done not there yet) granted another node's claim, and the
      # job ran twice: a cron slot on two nodes 70 ms apart (found by the
      # soak, 2026-12-28).
      def release(conn, id)
        conn.execute("DELETE FROM #{SCHEMA}.vs_claims WHERE idx = #{conn.quote(Schema::JOB_CLAIMS)} AND record_id = #{conn.quote(id)}")
      end

      # The replicator's turn (every poll, and when changes arrive): cron
      # slots, then the jobs due that this node may run. None while it
      # catches up (back from an outage, far behind): its rows of the jobs
      # are stale, and so is the data a job would work on (past
      # CATCH_UP_MOST it serves all the same, and runs them).
      def tick!(conn = ActiveRecord::Base.connection)
        me = Node.state(conn) or return 0
        return 0 unless me[:state] == 'active'
        return 0 if (catching = Node.catching_up(conn)) && !catching[:serving]
        release_gone!(conn)
        cron!(conn)
        dispatch!(conn, me)
      end

      # Jobs running on a node removed for good (every row of its name gone):
      # its backend went with it, so they're the cluster's again (an any-node
      # job: another node claims it; an owner job waits for its owner). A name
      # not known here yet (its membership on its way) is left alone.
      def release_gone!(conn)
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_jobs j SET state = 'pending', node = NULL, started_at = NULL
          WHERE j.state = 'running' AND j.node IS NOT NULL
            AND EXISTS (SELECT 1 FROM #{SCHEMA}.vs_nodes n WHERE n.node = j.node)
            AND NOT EXISTS (SELECT 1 FROM #{SCHEMA}.vs_nodes n WHERE n.node = j.node AND n.state <> 'gone')
        SQL
      end

      # The job backends' queues, local to each node (§14): their tables that
      # hold jobs and the processes running them.
      BACKEND_QUEUES = %w[skiplock.jobs skiplock.workers
                          public.solid_queue_jobs public.solid_queue_processes
                          public.good_jobs public.good_job_executions public.good_job_processes public.good_job_batches].freeze

      # A copy of another node's database becoming a node (join, rejoin): its
      # backend's queue is that node's local jobs, waiting or running there,
      # copied with the rest, and not this node's to run: one queued to send a
      # mail would send it twice. Emptied before the app starts here. Returns
      # {table => jobs it held}.
      def clear_backend!(conn)
        tables = conn.select_values(<<~SQL)
          SELECT n.nspname || '.' || c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE c.relkind IN ('r', 'p') AND n.nspname || '.' || c.relname IN (#{BACKEND_QUEUES.map { |t| "'#{t}'" }.join(', ')})
        SQL
        return {} if tables.empty?
        counts = tables.to_h { |table| [ table, conn.select_values("SELECT count(*) FROM #{table}").first.to_i ] }
        conn.execute("TRUNCATE #{tables.join(', ')} CASCADE")
        counts
      end

      # A node (re)joined under its name: the jobs its lost database was
      # running are the cluster's again (its backend's queue went with it).
      def release_node!(conn, node)
        conn.execute(<<~SQL)
          UPDATE #{SCHEMA}.vs_jobs SET state = 'pending', node = NULL, started_at = NULL
          WHERE state = 'running' AND node = #{conn.quote(node)}
        SQL
      end

      def dispatch!(conn, me)
        skip_missed_slots!(conn)
        due = conn.select_rows(<<~SQL)
          SELECT id, kind, owner FROM #{SCHEMA}.vs_jobs
          WHERE state = 'pending' AND (scheduled_at IS NULL OR scheduled_at <= now()) ORDER BY scheduled_at NULLS FIRST, created_at LIMIT 100
        SQL
        due.count do |id, kind, owner|
          case kind
          when 'owner' then next false unless owner == me[:node]
          when 'any' then next false unless claim(conn, id)
          end
          start(conn, id, me)
        end
      end

      # A majority of the cluster's active nodes (this one included) must
      # grant it (§14.3): only one side of a split has one.
      def claim(conn, id)
        local = Sql.new(conn.raw_connection)
        total = Node.peers(conn).size + 1
        Claims.new(local, Claiming.peers).claim_job(Schema::JOBS, id, total)
      end

      # Running here: the row says so (replicated), and the app's backend gets
      # a RunJob, in one transaction.
      def start(conn, id, me)
        ActiveRecord::Base.transaction do
          taken = conn.update("UPDATE #{SCHEMA}.vs_jobs SET state = 'running', node = #{conn.quote(me[:node])}, started_at = now() WHERE id = #{conn.quote(id)} AND state = 'pending'")
          raise ActiveRecord::Rollback if taken.zero?
          RunJob.perform_later(id)
        end
        true
      end

      # A cron job's slots still pending behind a later one of its class (its
      # owner was away, or nothing could run it): skipped, as a node that was
      # down doesn't make up missed slots (§14.4); only the latest runs.
      # (Found in postgrid: 568 sync slots waiting, all to run one by one.)
      # A cron slot is told from the class's other jobs by its id. A slot
      # older than the keep is skipped too, the latest of its class or not:
      # every other node ran it long since and may have pruned its row (each
      # prunes its finished jobs after the keep), and a claim finds no voter
      # refusing it then (found by the soak with a short keep: a node back
      # from longer away ran a slot the others had run and pruned).
      def skip_missed_slots!(conn, keep: Replication.settings&.keep_seconds || MIN_KEEP)
        names = cron_classes.map(&:name)
        return if names.empty?
        rows = conn.select_rows(<<~SQL)
          SELECT id, job_class, created_at FROM #{SCHEMA}.vs_jobs
          WHERE state = 'pending' AND job_class IN (#{names.map { |n| conn.quote(n) }.join(', ')})
        SQL
        slots = rows.select do |id, klass, at|
          id == Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_cron:#{klass}:#{Time.parse(at.to_s).utc.iso8601}")
        end
        missed = slots.group_by { |_, klass, _| klass }.flat_map { |_, same| same.sort_by { |_, _, at| Time.parse(at.to_s) }[0...-1].map(&:first) }
        stale = Time.now.utc - keep.to_i
        missed |= slots.select { |_, _, at| Time.parse(at.to_s).utc < stale }.map(&:first)
        return if missed.empty?
        conn.execute("UPDATE #{SCHEMA}.vs_jobs SET state = 'skipped', finished_at = now() WHERE state = 'pending' AND id IN (#{missed.map { |id| conn.quote(id) }.join(', ')})")
      end

      # An owner job's node: the class's own, else replication.yml's jobs.owner.
      def owner_of(owner) = (owner.presence || Replication.settings&.jobs_owner).presence&.to_s

      # Each node inserts the current slot of every vs_cron job, with an id and
      # a version made from the class and the slot, and the same data (its
      # enqueued_at the slot's: cron_data): the copies are one row. Equal
      # versions are never told apart, so data that differed (ActiveJob's
      # serialize stamps the moment it runs) stayed each node's own: found in
      # postgrid, every slot's row different on each node by its enqueued_at,
      # an inconsistency the daily check reported.
      def cron!(conn, now = Time.now.utc)
        slot = Time.utc(now.year, now.month, now.day, now.hour, now.min)
        cron_classes.each do |klass|
          next unless klass.vs_cron_schedule.match?(slot)
          id = Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_cron:#{klass.name}:#{slot.iso8601}")
          next if conn.select_value("SELECT 1 FROM #{SCHEMA}.vs_jobs WHERE id = #{conn.quote(id)}")
          version = ((slot.to_i * 1000) - Schema::EPOCH_MS) << 20 # origin 0: the same on every node
          kind, owner = klass.vs_replicated_as
          if kind == :owner
            # the class's owner, else jobs.owner (found in postgrid: neither was
            # read, every slot's owner empty, none ever dispatched). Without
            # either, each node would name itself: none for the cluster to agree on
            owner = owner_of(owner)
            unless owner
              Rails.logger&.error("vue_scaffold replication: #{klass.name}: a cron owner job without an owner (vs_replicated owner: or replication.yml jobs.owner): not scheduled") if defined?(Rails)
              next
            end
          end
          ActiveRecord::Base.transaction do
            conn.execute("SET LOCAL vs.version = '#{version}'")
            conn.exec_query(<<~SQL, 'vs_jobs', [ id, klass.name, JSON.generate(cron_data(klass, id, slot)), kind.to_s, owner ])
              INSERT INTO #{SCHEMA}.vs_jobs (id, job_class, data, kind, owner, created_at) VALUES ($1, $2, $3::jsonb, $4, $5, #{conn.quote(slot)})
              ON CONFLICT (id) DO NOTHING
            SQL
          end
        end
      end

      # a slot's job as every node writes it: nothing of the moment or the
      # node in it (ActiveJob's serialize puts the time it runs in
      # enqueued_at: the slot's instead)
      def cron_data(klass, id, slot)
        job = klass.new
        job.job_id = id
        job.serialize.merge('enqueued_at' => slot.utc.iso8601(9))
      end

      def cron_classes
        Rails.application.eager_load! if defined?(Rails) && !Rails.application.config.eager_load && !@loaded
        @loaded = true
        ActiveJob::Base.descendants.select { |k| k.respond_to?(:vs_cron_schedule) && k.vs_cron_schedule }
      end

      # A cron expression: minute hour day-of-month month day-of-week (`*`,
      # numbers, `a-b`, lists, `/step`; Sunday is 0 or 7).
      class Cron
        RANGES = [ 0..59, 0..23, 1..31, 1..12, 0..7 ].freeze

        def initialize(expression)
          parts = expression.to_s.split
          raise ArgumentError, "cron: five fields, not #{expression.inspect}" unless parts.size == 5
          @fields = parts.zip(RANGES).map { |part, range| parse(part, range) }
          @fields[4] = @fields[4].map { |d| d % 7 }.uniq
          @dom_any, @dow_any = parts[2] == '*', parts[4] == '*'
        end

        def match?(time)
          minute, hour, dom, month, dow = @fields
          return false unless minute.include?(time.min) && hour.include?(time.hour) && month.include?(time.month)
          day = dom.include?(time.day)
          week = dow.include?(time.wday)
          # cron's rule: both day fields restricted means either may match
          @dom_any || @dow_any ? day && week : day || week
        end

        private

        def parse(part, range)
          part.split(',').flat_map do |piece|
            base, step = piece.split('/')
            step = (step || 1).to_i
            from, to = base == '*' ? [ range.first, range.last ] : base.split('-').map(&:to_i).then { |a, b| [ a, b || (step > 1 ? range.last : a) ] }
            raise ArgumentError, "cron: #{piece.inspect} out of #{range}" unless range.cover?(from) && range.cover?(to)
            (from..to).step(step).to_a
          end.uniq
        end
      end
    end
  end
end
