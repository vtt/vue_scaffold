# Route helpers for the host's config/routes.rb. Scaffold screens are not
# routed one by one: VueScaffold::Paths addresses them by model, the socket
# carries their commands, and one catch-all serves the page shell. Routes
# remain only for what HTTP must do: login/logout, SSO, password reset, the
# sign-in pages, downloads, uploads and links in emails.
#
# Everything is drawn under an optional locale and config.mount_path
# ('/admin' by default), leaving the rest of the site to the app. It has its
# own locale scope: call it outside the app's.
#
#   Rails.application.routes.draw do
#     root 'pages#home'                  # the app's own
#     vue_scaffold do                    # (/:locale)/admin/...: root, sessions, downloads, ...; the socket at /admin/ws
#       post 'projects/:id/import', to: 'projects#import'  # the app's HTTP routes for its screens (uploads)
#     end                                # last in the block: the page shell for scaffold URLs
#   end
module VueScaffold::Routes
  LOCALE = /[a-z]{2}(-[A-Za-z]{2,4})?/

  # cable: false when the app mounts Action Cable itself (then pass its path
  # as config.cable_path, so the client connects there).
  def vue_scaffold(locale: LOCALE, cable: true, &block)
    mount ActionCable.server => VueScaffold.config.cable_path if cable
    scope '(:locale)', locale: locale do
      own = VueScaffold::Routes.login_path
      scope(own) { vue_scaffold_login_pages('') } if own # (config.login_path: the sign-in pages at the app's path)
      draw = lambda do
        vue_scaffold_routes
        yield if block
        vue_scaffold_shell
      end
      path = VueScaffold.config.mount_path
      path.empty? ? draw.call : scope(path, &draw)
    end
  end

  def vue_scaffold_routes
    get '/', to: 'vue_scaffold/sessions#root', as: :vue_scaffold_root # the dashboard
    vue_scaffold_login_pages('login/') unless VueScaffold::Routes.login_path # (else at config.login_path)
    match 'logout', to: 'vue_scaffold/logins#destroy', via: %i[post delete], as: :vue_scaffold_logout
    resources :sessions, controller: 'vue_scaffold/sessions', only: %i[create destroy] do
      get 'sso', on: :collection
      get 'authorize', on: :collection
      post 'sso_code', on: :collection
      post 'confirm', on: :collection
      post 'reset_password', on: :collection
      post 'passkey_options', on: :collection          # signing in with a passkey: the device's options
      post 'passkey', on: :collection                  # ... and its answer
      post 'passkey_register_options', on: :collection # adding one of one's own: the device's options
      post 'passkey_register', on: :collection         # ... and the new passkey
      post 'passkey_confirm_options', on: :collection  # confirming it's them with one of their own: the device's options
      post 'passkey_confirm', on: :collection          # ... and its answer
    end
    get 'translations/download', to: 'vue_scaffold/translations#download', as: :download_translations
    # export and import of Serializable models, at their paths (/projects/serialize_all, ...)
    match '*vs_path', to: 'vue_scaffold/serialization#perform', via: %i[get post], format: false,
                      constraints: ->(request) { VueScaffold::Routes.serialization_request?(request) }
    # file columns (VueScaffold::Attachments), at the record's path: /projects/:id/attachment?column=...
    # GET downloads; POST/PUT upload, DELETE removes (also POST with _method=delete, from an HTML form)
    get '*vs_path', to: 'vue_scaffold/attachments#show', format: false,
                    constraints: ->(request) { VueScaffold::Paths.resolve(request.path, 'GET')&.action == 'attachment' }
    match '*vs_path', to: 'vue_scaffold/attachments#change', via: %i[post put patch delete], format: false,
                      constraints: ->(request) { VueScaffold::Paths.resolve(request.path, request.request_method)&.action == 'attachment' }
  end

  # The sign-in pages (HTML) for the app's own pages (VueScaffold::Authentication),
  # at `prefix` ('login/' under the mount path; '' inside config.login_path's scope)
  def vue_scaffold_login_pages(prefix)
    root = prefix.empty? ? '/' : prefix.chomp('/')
    get root, to: 'vue_scaffold/logins#new', as: :vue_scaffold_login
    post root, to: 'vue_scaffold/logins#create'
    get "#{prefix}code", to: 'vue_scaffold/logins#code', as: :vue_scaffold_login_code
    post "#{prefix}code", to: 'vue_scaffold/logins#verify_code'
    get "#{prefix}password", to: 'vue_scaffold/logins#password', as: :vue_scaffold_login_password
    post "#{prefix}password", to: 'vue_scaffold/logins#update_password'
    get "#{prefix}reset", to: 'vue_scaffold/logins#reset', as: :vue_scaffold_login_reset
    post "#{prefix}reset", to: 'vue_scaffold/logins#send_reset'
    get "#{prefix}sso", to: 'vue_scaffold/logins#sso', as: :vue_scaffold_login_sso
    get "#{prefix}remember", to: 'vue_scaffold/logins#remember', as: :vue_scaffold_login_remember # "Stay signed in on this device?"
    post "#{prefix}remember", to: 'vue_scaffold/logins#trust'
    delete "#{prefix}remember", to: 'vue_scaffold/logins#forget' # (this browser no longer remembered; the session stays)
    post "#{prefix}resume", to: 'vue_scaffold/logins#resume', as: :vue_scaffold_login_resume # (the dialog: a remembered device first)
  end

  # config.login_path, normalized ('/login'), or nil: under the mount path
  def self.login_path
    path = VueScaffold.config.login_path.to_s.strip.chomp('/')
    return nil if path.empty?
    raise ArgumentError, "config.login_path must be a path of the site ('/login'), not #{path.inspect}" unless path.match?(%r{\A/[A-Za-z0-9_\-/]+\z}) && !path.include?('//')
    path
  end

  def self.serialization_request?(request)
    target = VueScaffold::Paths.resolve(request.path, request.request_method)
    target.present? && (VueScaffold::Model::SERIALIZATION_ACTIONS.include?(target.action) || %w[download_csv upload_csv].include?(target.action))
  end

  # The page shell (HTML) for every scaffold URL, so links and reloads work.
  def vue_scaffold_shell
    get '*path', to: 'vue_scaffold/shell#index', format: false,
                 constraints: ->(request) { request.format.html? && VueScaffold::Paths.shell?(request.path) }
  end
end
