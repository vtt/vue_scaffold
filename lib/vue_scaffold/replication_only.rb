# The replication alone, nothing of the admin platform (no migration, routes,
# models, session store, translations, menus, helps or view helpers; neither
# vite_rails, activerecord-session_store nor ActionCable):
#
#   gem 'vue_scaffold', require: 'vue_scaffold/replication_only'
#
# What it brings: VueScaffold.configure (config.replication_role, ...), the
# Replication module, its health endpoint, claims, routing (on_primary) and
# replicated jobs, the vue_scaffold:replication:* tasks and the db:migrate
# hooks (docs/replication-only.md).
require 'vue_scaffold/version'
require 'vue_scaffold/config'
require 'vue_scaffold/core'
VueScaffold.replication_only!
require 'vue_scaffold/replication/railtie'
