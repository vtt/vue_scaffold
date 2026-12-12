# vue_scaffold's Capistrano tasks, for an app replicating across several
# servers (docs/design/replication.md). In the app's Capfile, after
# require 'capistrano/deploy':
#
#   require 'vue_scaffold/capistrano'
#
# replication:mesh (WireGuard among the nodes), replication:chrony,
# replication:pgsql, and the replicator's service around deploys
# (replication:start/stop/restart/status). Loads nothing of Rails.
load File.expand_path('capistrano/mesh.cap', __dir__)
load File.expand_path('capistrano/replicator.cap', __dir__)
