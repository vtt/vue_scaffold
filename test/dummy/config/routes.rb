Rails.application.routes.draw do
  # an app's API, signed in with API tokens (VueScaffold::ApiAuthentication)
  get 'api/projects', to: 'api_projects#index'
  put 'api/projects/:id', to: 'api_projects#update'
  vue_scaffold do # at the root (config.mount_path '/'): the tests' paths are /en/projects, ...; the socket at /ws
    post 'projects/:id/import', to: 'projects#import'
  end
end
