# The replication-only app's rake tasks (app.rb): ruby rake.rb task [task...]
require_relative 'app'
Rails.application.load_tasks
ARGV.each { |task| Rake::Task[task].invoke }
