require 'test_helper'

# Custom actions in a model's config: the url comes from the action's name and
# type, the verb is not needed (the socket ignores it), marked rows reach the
# action as objects however they were sent, and client actions stay in the
# browser.
class CustomActionsTest < ScaffoldTestCase
  test 'urls are derived from the name: member types at the member path, others at the collection path' do
    actions = Task.vs_normalized_config['actions']
    assert_equal '/en/tasks/:id/complete', actions['complete']['url']
    assert_nil actions['complete']['method']
    simulate = VueScaffold::User.vs_normalized_config['actions']['simulate'] # type 'security', member: true
    assert_equal '/en/users/:id/simulate', simulate['url']
    assert_equal '/en/projects/:id/import', Project.vs_normalized_config['actions']['import']['url']
  end

  test 'a derived url follows the locale' do
    VueScaffold::Language.find_or_create_by!(code: 'vi') { |l| l.name = 'Tiếng Việt'; l.english_name = 'Vietnamese' }
    I18n.with_locale(:vi) { assert_equal '/vi/tasks/:id/complete', Task.vs_normalized_config['actions']['complete']['url'] }
  end

  test 'collection actions, explicit urls and client actions' do
    config = { 'actions' => {
      'export' => { 'type' => 'collection' },
      'elsewhere' => { 'type' => 'member', 'url' => '/somewhere/else' },
      'copy_name' => { 'type' => 'member', 'client' => 'copy_name' }
    } }
    declared = Task.vs_config.deep_stringify_keys.deep_merge(config)
    Task.singleton_class.alias_method(:original_vs_config, :vs_config)
    Task.define_singleton_method(:vs_config) { declared }
    VueScaffold.config.cache.clear
    actions = Task.vs_normalized_config['actions']
    assert_equal '/en/tasks/export', actions['export']['url']
    assert_equal '/somewhere/else', actions['elsewhere']['url']
    assert_nil actions['copy_name']['url'] # runs in the browser, nothing to call
  ensure
    Task.singleton_class.alias_method(:vs_config, :original_vs_config)
    Task.singleton_class.remove_method(:original_vs_config)
    VueScaffold.config.cache.clear
    VueScaffold::Model.clear_configs
  end

  test 'batch update opens a form; other batch actions send the marks' do
    assert Project.vs_normalized_config['actions']['update']['batch_form']
    assert_nil Task.vs_normalized_config['actions']['complete']['batch_form']
  end

  test 'a batch action sent as GET gets its marks as objects (a query carries them as JSON strings)' do
    sign_in(data.admin)
    task = data[:task]
    marks = [ { id: task.id, label: task.to_label, lock_version: nil }.to_json ]
    result = scaffold(:get, '/en/tasks/0/complete', { _batch_: marks })
    assert_equal 200, result.status, result.body.inspect
    assert task.reload.done
  end

  test 'a member action runs on its row; marked rows outside the rules are reported' do
    sign_in(data.member)
    assert_equal 200, scaffold(:put, "/en/tasks/#{data[:task].id}/complete").status
    assert data[:task].reload.done
    other = data[:other_task]
    result = scaffold(:put, '/en/tasks/0/complete', { _batch_: [ { id: other.id, label: other.name } ] })
    assert_match(/Orbit/, result.body.dig('_message_', 'text').to_s)
    assert_not other.reload.done
  end
end
