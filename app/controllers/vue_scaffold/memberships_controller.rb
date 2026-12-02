class VueScaffold::MembershipsController < VueScaffold::ApplicationController
  scaffold_model 'VueScaffold::Membership'

  def approve
    respond_to do |format|
      format.html do
        
      end
      format.all { head :no_content }
    end
  end
end
