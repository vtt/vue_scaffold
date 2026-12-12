# Jobs with effects that can't be undone wait until replication has settled
# (§11.3): a coupon isn't sent for a sign-up that may still lose its login to
# a record made on the other side of a split.
#
#   class SendWelcomeCoupon < ApplicationJob
#     vs_wait_settled              # the record: the first argument
#     # vs_wait_settled { arguments[1] }   # or what the block returns
#     def perform(user) = ...
#   end
#
# Not settled: the job is queued again in WAIT and doesn't run; settled, but
# the record is gone (it lost): it doesn't run at all. Replication off: it runs.
module VueScaffold
  module Replication
    module WaitSettled
      extend ActiveSupport::Concern

      WAIT = 30

      class_methods do
        def vs_wait_settled(&pick)
          around_perform do |job, run|
            record = pick ? job.instance_exec(&pick) : job.arguments.first
            if Replication.settled?(nil)
              run.call if record.nil? || !record.respond_to?(:id) || record.class.unscoped.exists?(record.id)
            else
              job.retry_job(wait: WAIT.seconds)
            end
          end
        end
      end
    end
  end
end
