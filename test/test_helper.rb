# The gem's own tests, run against test/dummy (a small app using the gem):
#   DB_HOST=... DB_USERNAME=... bin/test            (from the gem's directory)
ENV['RAILS_ENV'] = 'test'
require_relative 'support/database'
require_relative 'dummy/config/environment'
require 'rails/test_help'
require 'webmock/minitest'

WebMock.disable_net_connect!(allow_localhost: true)

# The test database is created and migrated (the gem's migration, then the
# dummy's) by the test runner, in processes of their own (bin/test): a
# process that boots before the database exists sees stale schema state.

Dir[File.join(__dir__, 'support', '*.rb')].sort.each { |file| require file }

# translations imported once, committed (not rolled back with the first test)
VueScaffold::Language.find_or_create_by!(code: 'en') { |l| l.name = 'English'; l.english_name = 'English' }
VueScaffold::Language.set_available_locales
VueScaffold::Translations.to_database
# one time for every imported translation: the Translations list sorts by it
# (updated_at, then its tie-breakers), and a database kept between runs had
# rows a changed locale file updated, first in the list here, not on CI's
# fresh one (the snapshots differed); created_at = updated_at: still "as imported"
VueScaffold::Translation.unscoped.update_all(created_at: Time.utc(2026, 1, 1), updated_at: Time.utc(2026, 1, 1))
VueScaffold::Translations.from_database
VueScaffold::Translations::CACHE['init'] = true
VueScaffold::Models::Configuration.seed!(force: true)
# site_host defaults to this machine's name (hostname -f), the notifications'
# sender noreply@ it, and site_email (the site admin's) is set: the same on
# every machine, so snapshots match on CI
# (written as seeded: no audit entry, no new lock version)
VueScaffold::Configuration.unscoped.find_by!(name: 'site_host').update_columns(value: 'www.example.com')
VueScaffold::Configuration.unscoped.find_by!(name: 'site_email').update_columns(value: 'webmaster@www.example.com')
Rails.application.config.action_mailer.default_url_options = { host: 'www.example.com' }
VueScaffold.config.cache.clear
# downloads' disk cache: a folder of this run's (each file once, by digest)
VueScaffold.config.attachment_cache_path = Dir.mktmpdir('vs_files')
VueScaffold.config.import_queue_adapter = nil # imports on the app's (test) adapter: perform_enqueued_jobs runs them
VueScaffold.config.export_queue_adapter = nil # exports likewise
at_exit { FileUtils.rm_rf(VueScaffold.config.attachment_cache_path) if VueScaffold.config.attachment_cache_path.to_s.include?('vs_files') }
VueScaffold::Menus.sync! # the declared menus (the host's boot does this; the test database is new)
# replication: a write a cluster would refuse (a unique value set without a
# claim) fails its test, the gem's own code included (Replication::WriteCheck)
VueScaffold::Replication::WriteCheck.enable!
