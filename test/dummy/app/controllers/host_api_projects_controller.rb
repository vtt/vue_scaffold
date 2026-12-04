# An app's API controller on ApplicationController (RequestContext and API
# tokens together), for the tests: it runs as the token's user.
class HostApiProjectsController < ApplicationController
  include VueScaffold::ApiAuthentication

  def update
    project = Project.unscoped.find(params[:id])
    project.update!(name: params[:name])
    render json: { name: project.name } # (a refused write: 403, RequestContext)
  end
end
