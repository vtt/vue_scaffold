# An app's own controller on ApplicationController (RequestContext), for the
# tests: it writes without asking for current_user itself.
class HostProjectsController < ApplicationController
  def rename
    project = Project.unscoped.find(params[:id])
    project.update!(name: params[:name])
    render json: { name: project.name } # (a refused write: 403, RequestContext)
  end
end
