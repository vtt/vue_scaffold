require 'test_helper'

# A key looked up and missing is recorded for translators (VueScaffold::
# TranslationsJob): the job gets its default text and whether it counts,
# never the lookup's other values (a validation message's: the record
# itself, which the job won't load), so it never fails over and over.
class MissingTranslationsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup { clear_enqueued_jobs }

  test "a validation message's lookup (the record among its values): recorded, the record never queued" do
    key = "activerecord.errors.models.membership.attributes.user.zz_#{SecureRandom.hex(4)}"
    membership = VueScaffold::Membership.new
    I18n.t(key, model: 'Membership', attribute: 'User', value: nil, object: membership, base: membership, count: 1, default: 'User is required')
    job = enqueued_jobs.find { |j| j['job_class'] == 'VueScaffold::TranslationsJob' && j['arguments'][1] == key }
    assert job, 'recorded'
    assert_not_includes job['arguments'][2], 'ruby/object'                            # (only what the job needs)
    assert_nothing_raised { perform_enqueued_jobs }
    assert_equal 'User is required', VueScaffold::Translation.unscoped.find_by!(code: 'en', key: "#{key}.one").value
  end

  test 'a queue that can\'t take the job (a new database, before its jobs table): the lookup still answers, recording off for the process, one warning' do
    failing = Object.new
    def failing.perform_later(*) = raise(ActiveRecord::StatementInvalid, 'PG::UndefinedTable: relation "skiplock.jobs" does not exist')
    VueScaffold::Translations.remove_instance_variable(:@recording_off) if VueScaffold::Translations.instance_variable_defined?(:@recording_off)
    first, second = "zz.new_db_#{SecureRandom.hex(4)}", "zz.new_db_#{SecureRandom.hex(4)}"
    logged = StringIO.new
    old_logger, Rails.logger = Rails.logger, ActiveSupport::Logger.new(logged)
    VueScaffold::TranslationsJob.define_singleton_method(:set) { |*| failing }
    assert_equal 'Replication', I18n.t(first, default: 'Replication')
    assert_equal 'Sign-ins', I18n.t(second, default: 'Sign-ins')
    assert_equal 1, logged.string.scan('not recording translations').size
    assert_not Rails.cache.exist?("vue_scaffold/missing_translation/en/#{first}"), 'left for a later process'
  ensure
    VueScaffold::TranslationsJob.singleton_class.remove_method(:set) if VueScaffold::TranslationsJob.singleton_class.method_defined?(:set, false)
    Rails.logger = old_logger if old_logger
    VueScaffold::Translations.remove_instance_variable(:@recording_off) if VueScaffold::Translations.instance_variable_defined?(:@recording_off)
  end

  test "a lookup inside a transaction (a migration's) when the job can't be queued: the transaction carries on" do
    failing = Object.new
    def failing.perform_later(*) = ActiveRecord::Base.connection.execute('SELECT * FROM zz_no_such_jobs_table') # (the real failure: a statement PostgreSQL refuses)
    VueScaffold::Translations.remove_instance_variable(:@recording_off) if VueScaffold::Translations.instance_variable_defined?(:@recording_off)
    VueScaffold::TranslationsJob.define_singleton_method(:set) { |*| failing }
    old_logger, Rails.logger = Rails.logger, ActiveSupport::Logger.new(StringIO.new)
    ActiveRecord::Base.transaction do
      assert_equal 'Sign-ins', I18n.t("zz.in_tx_#{SecureRandom.hex(4)}", default: 'Sign-ins')
      assert_equal 1, ActiveRecord::Base.connection.select_value('SELECT 1') # (not "current transaction is aborted")
    end
  ensure
    VueScaffold::TranslationsJob.singleton_class.remove_method(:set) if VueScaffold::TranslationsJob.singleton_class.method_defined?(:set, false)
    Rails.logger = old_logger if old_logger
    VueScaffold::Translations.remove_instance_variable(:@recording_off) if VueScaffold::Translations.instance_variable_defined?(:@recording_off)
  end

  test 'one queued before (a record in its YAML): dropped, not tried again' do
    old = YAML.dump({ 'object' => VueScaffold::Membership.new, 'default' => 'x' })
    VueScaffold::TranslationsJob.perform_later('en', "zz.old_#{SecureRandom.hex(4)}", old)
    assert_nothing_raised { perform_enqueued_jobs }
    assert_empty enqueued_jobs                                                          # (no retry)
  end
end
