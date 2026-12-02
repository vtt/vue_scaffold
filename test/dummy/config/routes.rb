Rails.application.routes.draw do
  mount ActionCable.server => '/ws'
  scope '(:locale)', locale: /\S{2}(-\S{2,4})?/ do
    vue_scaffold_routes
    post 'projects/:id/import', to: 'projects#import'
    vue_scaffold_shell # last: the page shell for scaffold URLs
  end
end
