require_relative 'boot'

require 'rails'
require 'active_record/railtie'
require 'action_controller/railtie'
require 'action_view/railtie'
require 'action_mailer/railtie'
require 'active_job/railtie'
require 'action_cable/engine'
require 'activerecord-import'
require 'activerecord/session_store'
require 'vue_scaffold'

# A small app that uses the gem, for the gem's own tests: the platform model
# classes (as `bin/rails generate vue_scaffold:install` creates them) and two
# models of its own, projects and their tasks.
module Dummy
  class Application < Rails::Application
    config.load_defaults 8.1
    config.root = File.expand_path('..', __dir__)
    config.eager_load = false
    config.hosts.clear
    config.action_mailer.delivery_method = :test
    config.action_mailer.default_url_options = { host: 'www.example.com' }
    config.active_job.queue_adapter = :test
    config.cache_store = :null_store
    config.action_cable.mount_path = nil # the vue_scaffold routes block mounts it (config.cable_path)
    config.i18n.default_locale = :en
    config.secret_key_base = 'dummy-secret-key-base-for-the-gem-tests-only'
    # the gem's tables live in the admin schema, which schema.rb leaves out: migrations only
    config.active_record.dump_schema_after_migration = false
  end
end
