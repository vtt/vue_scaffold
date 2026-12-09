Rails.application.routes.draw do
  # an app's API, signed in with API tokens (VueScaffold::ApiAuthentication)
  get 'api/projects', to: 'api_projects#index'
  put 'api/projects/:id', to: 'api_projects#update'
  put 'host/projects/:id', to: 'host_projects#rename'
  put 'host/api/projects/:id', to: 'host_api_projects#update'
  # an app's own pages behind the sign-in pages (VueScaffold::Authentication)
  get 'home', to: 'pages#home'
  get 'secret', to: 'pages#secret'
  post 'secret', to: 'pages#update'
  get 'app', to: 'app_pages#show' # (no locale in its path: vs_locale_in_path)
  get 'frontend', to: 'frontend_pages#providers' # (its own single sign-on: vs_sso)
  get 'frontend/link', to: 'frontend_pages#link'
  get 'whoami', to: 'pages#whoami'
  get 'whoami/simulating', to: 'simulating_pages#whoami' # (vs_simulation: opted in)
  vue_scaffold do # at the root (config.mount_path '/'): the tests' paths are /en/projects, ...; the socket at /ws
    post 'projects/:id/import', to: 'projects#import'
    get 'projects/:id/brief', to: 'projects#brief'
    get 'projects/:id/raw', to: 'projects#raw'
  end
end
