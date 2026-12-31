# What the replication-only app (app.rb) loaded, as JSON on its last line.
require_relative 'app'
require 'rack/mock'

ActiveSupport.run_load_hooks(:active_record, ActiveRecord::Base) unless ActiveRecord::Base.respond_to?(:vs_local_columns)
ActiveJob::Base # (its load hooks)
Rails.application.load_tasks

mail = VueScaffold::ReplicationMailer.alert_notice('ops@example.org', 'hel1', [ [ 'peer fal1 unreachable', false ] ], %w[hel1 fal1])
# the health endpoint's answer apart from the app's errors
failing = VueScaffold::Replication::Health.new(->(_env) { raise ArgumentError, 'the app' })
raised = begin
  failing.call('PATH_INFO' => '/x', 'REQUEST_METHOD' => 'GET')
  nil
rescue ArgumentError => e
  e.message
end
not_found = VueScaffold::Replication::Health.new(->(_env) { [ 404, {}, [ 'no' ] ] }).call('PATH_INFO' => '/x', 'REQUEST_METHOD' => 'GET').first

# the gem's own files (by its root: a checkout's path may itself name it,
# and the bundled gems with it, as CI's /home/runner/work/vue_scaffold does)
gem_root = File.expand_path('../../..', __dir__)
ours = ->(paths, dir) { paths.map(&:to_s).select { |path| File.expand_path(path).start_with?(File.join(gem_root, dir, '')) } }

puts JSON.generate(
  replication_only: VueScaffold.replication_only?,
  loaded: { engine: defined?(VueScaffold::Engine), vite: defined?(ViteRuby), session_store: defined?(ActiveRecord::SessionStore),
            cable: defined?(ActionCable), import: defined?(ActiveRecord::Import), jwt: defined?(JWT), rotp: defined?(ROTP),
            view_helper: defined?(VueScaffold::ViewHelper), routes: ActionDispatch::Routing::Mapper.ancestors.map(&:to_s).include?('VueScaffold::Routes') },
  session_store: Rails.application.config.session_store.name,
  available_locales: I18n.available_locales,
  controller: { ancestors: ApplicationController.ancestors.map(&:to_s).grep(/VueScaffold/), callbacks: ApplicationController.__callbacks[:process_action].map { |c| c.filter.to_s },
                rescues: ApplicationController.rescue_handlers.map(&:first) },
  record_not_found: Rack::MockRequest.new(Rails.application).get('/items/1').status,
  middleware: Rails.application.middleware.map(&:name).grep(/VueScaffold/),
  migrations: ours.(Rails.application.config.paths['db/migrate'].expanded, 'db'),
  locales: ours.(I18n.load_path, 'config'),
  macros: ActiveRecord::Base.respond_to?(:vs_local_columns),
  scaffold_macro: ActiveRecord::Base.respond_to?(:scaffold),
  jobs: ActiveJob::Base.include?(VueScaffold::Replication::WaitSettled) && ActiveJob::Base.respond_to?(:vs_replicated),
  tasks: Rake::Task.tasks.map(&:name).grep(/vue_scaffold/),
  migrate_prerequisites: Rake::Task['db:migrate'].prerequisites,
  mail: { from: mail.from, subject: mail.subject, text: mail.text_part.body.to_s },
  health: { raised: raised, not_found: not_found }
)
