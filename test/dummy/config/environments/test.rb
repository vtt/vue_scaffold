Rails.application.configure do
  config.enable_reloading = false
  config.eager_load = ENV['CI'].present? # (CI=1: production's boot order, to_prepare before eager loading)
  config.consider_all_requests_local = true
  config.action_controller.allow_forgery_protection = false
  config.active_support.deprecation = :stderr
end
