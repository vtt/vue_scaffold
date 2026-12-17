# vue_scaffold's Capistrano tasks, for an app replicating across several
# servers (docs/design/replication.md). In the app's Capfile, after
# require 'capistrano/deploy':
#
#   require 'vue_scaffold/capistrano'
#
# replication:mesh (WireGuard among the nodes), replication:chrony,
# replication:pgsql, the replicator's service around deploys
# (replication:start/stop/restart/status), and new nodes in a deploy: the
# first node of a new cluster, copies of a live one joined (replication:nodes:
# capistrano/nodes.cap). Loads nothing of Rails.
require_relative 'capistrano/sudo'
load File.expand_path('capistrano/mesh.cap', __dir__)
load File.expand_path('capistrano/replicator.cap', __dir__)
load File.expand_path('capistrano/nodes.cap', __dir__)
