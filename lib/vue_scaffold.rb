# The whole platform (an app's Gemfile: gem 'vue_scaffold'). For the
# replication alone, nothing of the admin platform: require: 'vue_scaffold/replication_only'.
# dependencies (an app's Gemfile need not list them)
require 'activerecord-import'
require 'activerecord/session_store'
require 'jwt'
require 'marcel'
require 'rotp'
require 'vite_rails'
require 'vue_scaffold/version'
require 'vue_scaffold/config'
require 'vue_scaffold/core'
raise LoadError, 'vue_scaffold: vue_scaffold/replication_only is loaded already; require one of the two' if VueScaffold.replication_only?

require 'vue_scaffold/engine'
require 'vue_scaffold/replication/railtie'
