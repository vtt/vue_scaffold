Rails.application.routes.draw do
  mount ActionCable.server => '/ws'
  vue_scaffold do # at the root (config.mount_path '/'): the tests' paths are /en/projects, ...
    post 'projects/:id/import', to: 'projects#import'
  end
end
