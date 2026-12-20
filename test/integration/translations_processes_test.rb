require 'test_helper'

# Every process (each Puma worker, the job runner, each node) offers the
# languages and translations as they are in the database: a change saved in
# one (or replicated from another node) writes the shared version, and each
# process loads again on its next request, cable command or job. Loading never
# writes the version (no process sets the others off). A setting's value is
# never copied into one process's memory (site_host: no mailer host kept).
class TranslationsProcessesTest < ScaffoldTestCase
  class LocaleJob < ActiveJob::Base
    def perform = (self.class.seen = I18n.available_locales.dup)
    class << self
      attr_accessor :seen
    end
  end

  setup do
    @cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new # (the app's shared cache; the dummy app's is a null store)
    @locales = I18n.available_locales
    @language = VueScaffold::Language.unscoped.find_or_initialize_by(code: 'fr') { |l| l.english_name = 'French'; l.name = 'Français' }
    @enabled = @language.persisted? && @language.enabled
    VueScaffold.trusted_write { @language.update!(enabled: false) } # (a change saved here: the version written)
    VueScaffold::Translations.prepare!
    @loads = 0
    loads = -> { @loads += 1 }
    original = VueScaffold::Translations.method(:from_database)
    VueScaffold::Translations.define_singleton_method(:from_database) { |*args| loads.call; original.call(*args) }
    @original = original
  end

  teardown do
    VueScaffold::Translations.define_singleton_method(:from_database, @original)
    @language.update_columns(enabled: @enabled)
    Rails.cache = @cache
    I18n.available_locales = @locales
    I18n.locale = I18n.default_locale
  end

  # what another process does when it saves: the row, then (after_commit) the version
  def saved_elsewhere(**columns)
    @language.update_columns(**columns)
    VueScaffold::Translations.changed!
  end

  test 'a language enabled in another process: offered here on the next request; nothing changed, nothing loaded again' do
    assert_not_includes I18n.available_locales, :fr
    saved_elsewhere(enabled: true)
    assert_not_includes I18n.available_locales, :fr                                            # (until this process's next request)
    VueScaffold::Translations.prepare!
    assert_includes I18n.available_locales, :fr
    assert_equal 1, @loads
    version = Rails.cache.read(VueScaffold::Translations::VERSION_KEY)
    3.times { VueScaffold::Translations.prepare! }
    assert_equal [ 1, version ], [ @loads, Rails.cache.read(VueScaffold::Translations::VERSION_KEY) ] # (reading never writes it: processes never set each other off)
    saved_elsewhere(enabled: false)
    VueScaffold::Translations.prepare!
    assert_not_includes I18n.available_locales, :fr
  end

  test 'a translation edited in another process: used here on the next request' do
    VueScaffold::Translation.unscoped.where(code: 'en', key: 'scaffold.buttons.search').update_all(value: 'Find it', updated_at: Time.current)
    VueScaffold::Translations.changed!
    VueScaffold::Translations.prepare!
    assert_equal 'Find it', I18n.t('scaffold.buttons.search', locale: :en)
  end

  # hel1: a lookup with a default recorded "activerecord.attributes.
  # email/list_recipient.status.automatic" = "?", making the Status label a
  # hash ({ automatic: "?" }) and the dashboard fail; the row deleted, every
  # process kept it until restarted (loading again only added)
  test 'a translation deleted or emptied in another process: gone here on the next request too, the label working again' do
    stray = VueScaffold::Translation.create!(code: 'en', key: 'activerecord.attributes.project.name.automatic', value: '?')
    VueScaffold::Translations.prepare!
    assert_raises(I18n::InvalidPluralizationData) { Project.human_attribute_name(:name, count: 1) } # (the label a hash: as on hel1)
    VueScaffold::Translation.unscoped.where(id: stray.id).delete_all                          # deleted elsewhere (its after_commit: the version)
    VueScaffold::Translations.changed!
    VueScaffold::Translations.prepare!
    assert_equal 'Name', Project.human_attribute_name(:name, count: 1)
    assert_not I18n.exists?('activerecord.attributes.project.name.automatic', :en)
    edited = VueScaffold::Translation.unscoped.find_by!(code: 'en', key: 'scaffold.buttons.search')
    edited.update!(value: 'Find')
    VueScaffold::Translations.prepare!
    assert_equal 'Find', I18n.t('scaffold.buttons.search', locale: :en)
    edited.update_columns(value: nil)                                                            # emptied elsewhere: the file's again
    VueScaffold::Translations.changed!
    VueScaffold::Translations.prepare!
    assert_equal 'Search', I18n.t('scaffold.buttons.search', locale: :en)
  ensure
    VueScaffold::Translation.unscoped.where(code: 'en', key: 'scaffold.buttons.search').update_all(value: 'Search')
    VueScaffold::Translations.changed!
    VueScaffold::Translations.prepare!
  end

  test 'a job: the languages as they are now, as a request' do
    saved_elsewhere(enabled: true)
    LocaleJob.perform_now
    assert_includes LocaleJob.seen, :fr
  end

  test 'changed on another node (replication): the version written; the cache cleared: loaded once from the database' do
    before = Rails.cache.read(VueScaffold::Translations::VERSION_KEY)
    VueScaffold::Language.vs_on_replicated({})
    assert_not_equal before, Rails.cache.read(VueScaffold::Translations::VERSION_KEY)
    before = Rails.cache.read(VueScaffold::Translations::VERSION_KEY)
    VueScaffold::Translation.vs_on_replicated({})
    assert_not_equal before, Rails.cache.read(VueScaffold::Translations::VERSION_KEY)
    VueScaffold::Translations.prepare!
    Rails.cache.clear
    @language.update_columns(enabled: true, updated_at: Time.current)
    VueScaffold::Translations.prepare!
    assert_includes I18n.available_locales, :fr
  end

  test "site_host saved: no mailer host kept in this process's memory" do
    before = Rails.application.config.action_mailer.default_url_options
    VueScaffold.trusted_write { VueScaffold::Configuration.find_or_initialize_by(name: 'site_host').tap { |c| c.category = 'string'; c.value = 'elsewhere.example.org' }.save! }
    assert_equal before, Rails.application.config.action_mailer.default_url_options
    assert_equal 'elsewhere.example.org', VueScaffold::Configuration['site_host']
  end
end
