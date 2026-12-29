# A Rails app with the replication alone (vue_scaffold/replication_only), as
# identity-server is: cookie sessions, languages of its own, its own
# ApplicationController. Its folder: VS_RO_ROOT (config/database.yml and
# config/replication.yml there), else a new one whose database is never
# reached. Run in processes of their own by test/lib/replication_only_test.rb
# (boot.rb: what it loaded; rake.rb: its tasks).
require 'bundler/setup'
require 'json'
require 'tmpdir'
require 'rails'
require 'active_record/railtie'
require 'action_controller/railtie'
require 'action_mailer/railtie'
require 'active_job/railtie'
require 'vue_scaffold/replication_only'

root = ENV['VS_RO_ROOT'].presence || Dir.mktmpdir('vs-replication-only').tap { |dir| at_exit { FileUtils.rm_rf(dir) } }
unless File.exist?(File.join(root, 'config/database.yml'))
  FileUtils.mkdir_p(File.join(root, 'config'))
  File.write(File.join(root, 'config/database.yml'), "test:\n  adapter: postgresql\n  database: vs_replication_only_never_connected\n")
end

class ReplicationOnlyApp < Rails::Application
  config.load_defaults 8.1
  config.eager_load = false
  config.secret_key_base = 'x' * 64
  config.logger = Logger.new(nil)
  config.session_store :cookie_store, key: '_identity_session'
  config.i18n.available_locales = %i[en vi]
  config.action_dispatch.show_exceptions = :rescuable
  config.hosts.clear
  config.active_job.queue_adapter = :inline
  config.action_mailer.delivery_method = :test
  config.action_mailer.default_url_options = { host: 'id.example.org' }
end
ReplicationOnlyApp.config.root = root
VueScaffold.configure { |config| config.replication_role = ENV['VS_RO_ROLE'] } if ENV['VS_RO_ROLE']
ReplicationOnlyApp.initialize!

class ApplicationController < ActionController::Base; end

class ItemsController < ApplicationController
  def show = raise(ActiveRecord::RecordNotFound, 'no such item')
end

Rails.application.routes.draw { get '/items/:id' => 'items#show' }
