# Deletes expired sessions (Session.delete_expired!: not written for longer
# than session_expiry) and remembered devices unused for too long. Run it
# daily: once for the cluster with replication (its deletes replicate; on
# every node at once they deadlocked), else Skiplock schedules it by its
# CRON; with another scheduler, enqueue it daily
# (VueScaffold::SessionsCleanupJob.perform_later) or run
# bin/rails vue_scaffold:sessions:cleanup.
class VueScaffold::SessionsCleanupJob < ActiveJob::Base
  queue_as :default
  vs_cluster_cron '11 0 * * *' # daily at 00:11

  def perform
    VueScaffold::Session.delete_expired!
    VueScaffold::TrustedDevice.delete_expired! # (remembered devices unused for session_trusted_device_days)
  end
end
