# An app's API signed in with API tokens (VueScaffold::ApiAuthentication),
# for the tests.
class ApiProjectsController < ActionController::API
  include VueScaffold::ApiAuthentication

  def index
    render json: { login: current_api_user.login, names: Project.authorized_query(current_api_user).order(:name).pluck(:name) }
  end

  def update
    project = Project.authorized_query(current_api_user, 'update').find(params[:id])
    project.update!(name: params[:name])
    render json: { name: project.name }
  end
end
