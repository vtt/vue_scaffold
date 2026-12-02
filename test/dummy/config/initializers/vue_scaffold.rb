Rails.application.config.to_prepare do
  VueScaffold.configure do |config|
    config.layout = 'scaffold'
    config.parent_mailer = 'ActionMailer::Base'
  end
end
