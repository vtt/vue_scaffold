# Route helpers for the host's config/routes.rb. Scaffold screens are not
# routed one by one: VueScaffold::Paths addresses them by model, the socket
# carries their commands, and one catch-all serves the page shell. Routes
# remain only for what HTTP must do: login/logout, SSO, password reset,
# downloads, uploads and links in emails.
#
#   Rails.application.routes.draw do
#     scope '(:locale)', locale: /.../ do
#       vue_scaffold_routes            # root, sessions, downloads, ...
#       # the host's HTTP-only routes (uploads, public pages)
#       vue_scaffold_shell             # last: the page shell for scaffold URLs
#     end
#   end
module VueScaffold::Routes
  def vue_scaffold_routes
    root 'vue_scaffold/sessions#root'
    resources :sessions, controller: 'vue_scaffold/sessions', only: %i[create destroy] do
      get 'sso', on: :collection
      get 'authorize', on: :collection
      post 'reset_password', on: :collection
    end
    get 'translations/download', to: 'vue_scaffold/translations#download', as: :download_translations
    get 'memberships/:id/approve', to: 'vue_scaffold/memberships#approve', as: :approve_membership
    # export and import of Serializable models, at their paths (/projects/serialize_all, ...)
    match '*vs_path', to: 'vue_scaffold/serialization#perform', via: %i[get post], format: false,
                      constraints: ->(request) { VueScaffold::Routes.serialization_request?(request) }
  end

  def self.serialization_request?(request)
    target = VueScaffold::Paths.resolve(request.path, request.request_method)
    target.present? && VueScaffold::Model::SERIALIZATION_ACTIONS.include?(target.action)
  end

  # The page shell (HTML) for every scaffold URL, so links and reloads work.
  def vue_scaffold_shell
    get '*path', to: 'vue_scaffold/shell#index', format: false,
                 constraints: ->(request) { request.format.html? && VueScaffold::Paths.shell?(request.path) }
  end
end
