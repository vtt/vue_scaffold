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

  test 'one queued before (a record in its YAML): dropped, not tried again' do
    old = YAML.dump({ 'object' => VueScaffold::Membership.new, 'default' => 'x' })
    VueScaffold::TranslationsJob.perform_later('en', "zz.old_#{SecureRandom.hex(4)}", old)
    assert_nothing_raised { perform_enqueued_jobs }
    assert_empty enqueued_jobs                                                          # (no retry)
  end
end
