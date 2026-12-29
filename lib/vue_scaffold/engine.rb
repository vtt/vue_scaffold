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

    # The app's own alerts' health endpoint (app-alerts.md); replication's
    # parts are VueScaffold::Replication::Railtie's (both modes)
    initializer 'vue_scaffold.alerts' do |app|
      app.middleware.use VueScaffold::Alerts::Health
    end

    initializer 'vue_scaffold.model_macro' do
      ActiveSupport.on_load(:active_record) do
        extend VueScaffold::Model::Macro
      end
    end
  end
end
