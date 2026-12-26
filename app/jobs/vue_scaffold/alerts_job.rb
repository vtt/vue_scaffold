# The app's alerts' round (VueScaffold::Alerts.round!: checks due, events
# expired, emails) without replication, every minute. Skiplock schedules it
# by its CRON; with another scheduler, enqueue it every minute
# (VueScaffold::AlertsJob.perform_later) or run bin/rails vue_scaffold:alerts:check
# from cron. With replication the replicator runs the round instead (its own
# process: a job backend that has stopped is still reported), and this does
# nothing; likewise while app alerts aren't configured.
class VueScaffold::AlertsJob < ActiveJob::Base
  queue_as :default
  CRON = '* * * * *' # every minute

  def perform
    return if VueScaffold::Replication.enabled? || !VueScaffold.config.alerts.configured?
    VueScaffold::Alerts.round!
  end
end
