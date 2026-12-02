Rails.application.routes.draw do
  vue_scaffold do # at the root (config.mount_path '/'): the tests' paths are /en/projects, ...; the socket at /ws
    post 'projects/:id/import', to: 'projects#import'
  end
end
