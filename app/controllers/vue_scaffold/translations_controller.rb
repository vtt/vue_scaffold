class VueScaffold::TranslationsController < VueScaffold::ApplicationController
  scaffold_model 'VueScaffold::Translation'

  def download
    respond_to do |format|
      format.html do
        if VueScaffold::Translation.download_authorized_for?(vs_user)
          send_data(VueScaffold::Translation.to_yaml(I18n.locale), filename: "#{I18n.locale}.yaml")
        else
          head(vs_user ? :forbidden : :unauthorized)
        end
      end
      format.all { head :no_content }
    end
  end
end
