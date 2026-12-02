require 'test_helper'

# A model's name in messages and labels is plural when it counts more (or
# none), also for models the app hasn't translated: Rails alone would say
# "project" for any count.
class PluralNamesTest < ScaffoldTestCase
  test 'singular for one, plural otherwise, without a translation' do
    assert_equal 'Project', VueScaffold.human_model_name(Project)
    assert_equal 'Projects', VueScaffold.human_model_name(Project, count: 2)
    assert_equal 'Projects', VueScaffold.human_model_name(Project, count: 0)
    assert_equal 'Project', Project.model_name.human(count: 2) # what Rails says by itself
  end

  test "an app's translation wins" do
    I18n.backend.store_translations(:en, activerecord: { models: { task: { one: 'Job', other: 'Jobs' } } })
    assert_equal [ 'Job', 'Jobs' ], [ VueScaffold.human_model_name(Task), VueScaffold.human_model_name(Task, count: 3) ]
  ensure
    I18n.backend.store_translations(:en, activerecord: { models: { task: nil } }) # untranslated again
  end

  test 'the list status, the screen label and the recycle bin count in words' do
    sign_in(data.admin)
    assert_equal 'Displaying projects 1-2 of 2', scaffold(:get, '/en/projects').status_text
    assert_equal 'Displaying project 1-1 of 1', scaffold(:get, '/en/projects', { _searching_: { text: 'Apollo' } }).status_text
    assert_equal 'Projects', Project.vs_normalized_config['label']
    [ data[:task], data[:other_task] ].each { |t| scaffold(:delete, "/en/tasks/#{t.id}", { lock_version: t.lock_version }) }
    assert_match(/recycle bin \(tasks\)/i, scaffold(:get, '/en/tasks/recycle_list').status_text)
    assert_equal 'Expunged 2 tasks', scaffold(:delete, '/en/tasks/recycle_expunge_all').status_text
  end

  test 'a missing name is recorded with singular and plural to correct' do
    VueScaffold::Translations::CACHE[:en]&.delete(:'activerecord.models.task')
    perform_enqueued_jobs { VueScaffold.human_model_name(Task); VueScaffold.human_model_name(Task, count: 2) }
    assert_equal({ 'activerecord.models.task.one' => 'Task', 'activerecord.models.task.other' => 'Tasks' },
                 VueScaffold::Translation.unscoped.where(code: 'en', key: %w[activerecord.models.task.one activerecord.models.task.other]).pluck(:key, :value).to_h)
  end
end
