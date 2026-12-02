# Read when routes are drawn, so set outside to_prepare. The tests address
# screens at the root; MountPathTest draws them under '/admin'.
VueScaffold.config.mount_path = '/'

Rails.application.config.to_prepare do
  VueScaffold.configure do |config|
    config.layout = 'scaffold'
    config.parent_mailer = 'ActionMailer::Base'
  end
end
