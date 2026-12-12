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

          def vs_cron_schedule = @vs_cron
        end
      end

      # Runs a replicated job on the node that dispatched it, through the
      # app's own backend (retries and a crash are its business).
      class RunJob < ActiveJob::Base
        def perform(vs_job_id)
          conn = ActiveRecord::Base.connection
          row = conn.select_one("SELECT data, state FROM #{SCHEMA}.vs_jobs WHERE id = #{conn.quote(vs_job_id)}")
          return unless row && row['state'] == 'running'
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
        release(id)
      end

      # Its claims, withdrawn everywhere (the crashed-claimant check frees what this misses).
      def release(id)
        Claiming.withdraw!(id, { Schema::JOB_CLAIMS => [ id ] })
      end

      # The replicator's turn (every poll, and when changes arrive): cron
      # slots, then the jobs due that this node may run.
      def tick!(conn = ActiveRecord::Base.connection)
        me = Node.state(conn) or return 0
        return 0 unless me[:state] == 'active'
        cron!(conn)
        dispatch!(conn, me)
      end

      def dispatch!(conn, me)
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

      # Each node inserts the current slot of every vs_cron job, with an id and
      # a version made from the class and the slot: the copies are one row.
      def cron!(conn, now = Time.now.utc)
        slot = Time.utc(now.year, now.month, now.day, now.hour, now.min)
        cron_classes.each do |klass|
          next unless klass.vs_cron_schedule.match?(slot)
          id = Digest::UUID.uuid_v5(Digest::UUID::URL_NAMESPACE, "vs_cron:#{klass.name}:#{slot.iso8601}")
          next if conn.select_value("SELECT 1 FROM #{SCHEMA}.vs_jobs WHERE id = #{conn.quote(id)}")
          version = ((slot.to_i * 1000) - Schema::EPOCH_MS) << 20 # origin 0: the same on every node
          job = klass.new
          job.job_id = id
          kind, owner = klass.vs_replicated_as
          ActiveRecord::Base.transaction do
            conn.execute("SET LOCAL vs.version = '#{version}'")
            conn.exec_query(<<~SQL, 'vs_jobs', [ id, klass.name, JSON.generate(job.serialize), kind.to_s, owner ])
              INSERT INTO #{SCHEMA}.vs_jobs (id, job_class, data, kind, owner, created_at) VALUES ($1, $2, $3::jsonb, $4, $5, #{conn.quote(slot)})
              ON CONFLICT (id) DO NOTHING
            SQL
          end
        end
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
