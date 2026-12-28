# Removes files from the download cache written more than
# config.attachment_cache_days ago (VueScaffold::Attachments.prune_cache!):
# a file downloaded after is written again. Run it daily. Skiplock
# schedules it by its CRON; with another scheduler, enqueue it daily
# (VueScaffold::AttachmentCacheCleanupJob.perform_later) or run
# bin/rails vue_scaffold:files:prune. On every node with replication: each
# node's cache is its own.
class VueScaffold::AttachmentCacheCleanupJob < ActiveJob::Base
  queue_as :default
  CRON = '23 0 * * *' # daily at 00:23

  def perform
    VueScaffold::Attachments.prune_cache!
  end
end
