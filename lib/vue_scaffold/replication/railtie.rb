require 'rails/railtie'

module VueScaffold
  module Replication
    # The replication's parts of a Rails app, in both modes: with the whole
    # platform (the Engine) and alone (vue_scaffold/replication_only).
    class Railtie < ::Rails::Railtie
      # Replication (config/replication.yml): the health endpoint, and at boot the
      # check that this is still the database the node was made in (a restored
      # one is stopped from writing before it serves anyone, §12.3).
      initializer 'vue_scaffold.replication' do |app|
        app.middleware.use VueScaffold::Replication::Health
        # saves claim their unique values across the cluster first (§10)
        ActiveSupport.on_load(:active_record) { include VueScaffold::Replication::Claiming if VueScaffold::Replication.enabled? }
        # writes refused for a unique value not claimed: kept, for the alerts (§15)
        # (and the models' replication declarations: vs_local_columns, vs_unique_after_the_fact, ...)
        ActiveSupport.on_load(:active_record) { extend VueScaffold::Replication::Declarations::Macros }
        ActiveSupport.on_load(:active_record) { VueScaffold::Replication::Refusals.subscribe! if VueScaffold::Replication.enabled? }
        # row locks outside on_primary, in a cluster: logged or raised (replication-routing.md §6.3)
        ActiveSupport.on_load(:active_record) { VueScaffold::Replication::Primary.watch_locks! if VueScaffold::Replication.enabled? }
        # each migration attaches the tables it changed in its own transaction (§13)
        ActiveSupport.on_load(:active_record) { ActiveRecord::Migration.prepend(VueScaffold::Replication::Migrating) if VueScaffold::Replication.enabled? }
        # on_primary refused (not exclusive for its whole timeout), or its block
        # cut off from the primary partway: 503 and the message
        # (replication-routing.md §6.2)
        ActiveSupport.on_load(:action_controller) do
          rescue_from 'VueScaffold::Replication::NotExclusive', 'VueScaffold::Replication::PrimaryLost' do |error| # (by name: resolved only when raised)
            response.set_header('Retry-After', '60') if error.is_a?(VueScaffold::Replication::NotExclusive)
            respond_to do |format|
              format.json { render json: { error: error.message }, status: :service_unavailable }
              format.any { render plain: error.message, status: :service_unavailable }
            end
          end
        end
        ActiveSupport.on_load(:active_job) do
          include VueScaffold::Replication::WaitSettled
          include VueScaffold::Replication::Jobs::Declarations # vs_replicated, vs_cron (§14)
        end
      end

      # Replication alone: the alert emails' mailer, from the gem's app/mailers
      # (the Engine's autoloading does it with the whole platform). Loaded on
      # first use, once config.parent_mailer is set.
      initializer 'vue_scaffold.replication_mailer' do
        if VueScaffold.replication_only?
          VueScaffold.autoload :ReplicationMailer, File.expand_path('../../../app/mailers/vue_scaffold/replication_mailer.rb', __dir__)
        end
      end

      config.after_initialize do
        if (warning = VueScaffold::Replication::Alerts.unemailed_warning)
          Rails.logger.warn("vue_scaffold replication: #{warning}")
        end
        if VueScaffold::Replication.enabled?
          begin
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              VueScaffold::Replication::Node.check!(conn) if conn.table_exists?("#{VueScaffold::SCHEMA}.vs_state")
            end
          rescue ActiveRecord::ActiveRecordError => e
            Rails.logger.warn("vue_scaffold replication: identity check skipped (#{e.class})")
          end
        end
      end

      # vue_scaffold:replication:* and the db:migrate hooks (here, not under
      # lib/tasks: the Engine loads every file there, and a task defined
      # twice runs twice)
      rake_tasks do
        load File.expand_path('../tasks/replication.rake', __dir__)
      end
    end
  end
end
