module VueScaffold
  class Engine < ::Rails::Engine
    # Lets every model declare `scaffold ...` (see VueScaffold::Model).
    # `vue_scaffold_concerns` / `vue_scaffold_routes` in the host's routes.rb.
    # menus declared by models (vs_config menu:), once the app has booted
    config.after_initialize { VueScaffold::Menus.sync_at_boot }
    config.after_initialize { VueScaffold::Helps.sync_at_boot } # the help pages (config/helps), after the menus
    config.after_initialize { VueScaffold::Auditable.ensure_columns! } # __vs_data__ on audited tables

    # model paths hold model classes: rebuild them when code reloads
    config.to_prepare { VueScaffold::Paths.reset!; VueScaffold::Model.clear_configs } # code reloaded: configs rebuilt
    # every scaffolded model's vs_config is readable, or the app doesn't start (on each reload in development)
    config.to_prepare { VueScaffold::Model.check_configs! }
    # config.aliases, config.alias_user ('User' = VueScaffold::User): now the models can load
    config.to_prepare { VueScaffold.apply_aliases! }

    # the gem's migration (db/migrate) runs with the host's db:migrate
    initializer 'vue_scaffold.migrations' do |app|
      paths['db/migrate'].expanded.each do |path|
        app.config.paths['db/migrate'] << path unless app.config.paths['db/migrate'].expanded.include?(path)
      end
    end

    initializer 'vue_scaffold.routes' do
      ActionDispatch::Routing::Mapper.include(VueScaffold::Routes)
    end

    # Sessions live in admin.sessions (the platform Session model): the
    # socket authenticates from them and logouts drop their sockets. The app
    # selects the store (config.session_store :active_record_store, ...).
    initializer 'vue_scaffold.session_store' do
      ActiveSupport.on_load(:active_record) do
        ActiveRecord::SessionStore::Session.serializer = :null   # data is a jsonb column
        ActiveRecord::SessionStore::Session.table_name = "#{VueScaffold::SCHEMA}.sessions"
      end
    end

    config.after_initialize do |app|
      unless app.config.session_store == ActionDispatch::Session::ActiveRecordStore
        Rails.logger.warn('vue_scaffold: set config.session_store :active_record_store (config/initializers/session_store.rb); logins need it')
      end
    end

    # Database-backed translations with missing-key tracking.
    initializer 'vue_scaffold.translations' do
      VueScaffold::Translations.install!
      # a job (its mails, notices) in the languages and translations as they
      # are now, as a request is (request_context, cable)
      ActiveSupport.on_load(:active_job) { before_perform { VueScaffold::Translations.prepare! } }
    end

    # vue_scaffold_meta_tags in every view.
    initializer 'vue_scaffold.helpers' do
      ActiveSupport.on_load(:action_view) { include VueScaffold::ViewHelper }
    end

    # Replication (config/replication.yml): the health endpoint, and at boot the
    # check that this is still the database the node was made in (a restored
    # one is stopped from writing before it serves anyone, §12.3).
    initializer 'vue_scaffold.replication' do |app|
      app.middleware.use VueScaffold::Replication::Health
      app.middleware.use VueScaffold::Alerts::Health # (the app's own alerts: app-alerts.md)
      # saves claim their unique values across the cluster first (§10)
      ActiveSupport.on_load(:active_record) { include VueScaffold::Replication::Claiming if VueScaffold::Replication.enabled? }
      # writes refused for a unique value not claimed: kept, for the alerts (§15)
      # (and the models' replication declarations: vs_local_columns, vs_unique_after_the_fact, ...)
      ActiveSupport.on_load(:active_record) { extend VueScaffold::Replication::Declarations::Macros }
      ActiveSupport.on_load(:active_record) { VueScaffold::Replication::Refusals.subscribe! if VueScaffold::Replication.enabled? }
      # row locks outside on_primary, in a cluster: logged or raised (replication-routing.md §6.3)
      ActiveSupport.on_load(:active_record) { VueScaffold::Replication::Primary.watch_locks! if VueScaffold::Replication.enabled? }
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

    initializer 'vue_scaffold.model_macro' do
      ActiveSupport.on_load(:active_record) do
        extend VueScaffold::Model::Macro
      end
    end
  end
end
