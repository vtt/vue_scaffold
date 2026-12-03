require 'test_helper'

# A json/jsonb column is left out of default forms; listed, it gets a JSON
# editor (form_ui :json): the text is parsed on save, invalid JSON refused.
class JsonColumnsTest < ScaffoldTestCase
  setup { sign_in(data.admin) }

  def create(attrs) = scaffold(:post, '/en/gadgets', { name: 'Widget' }.merge(attrs))

  test 'a listed jsonb column is a JSON editor; left out of default forms otherwise' do
    assert_equal %w[json json string], Gadget.vs_normalized_config.dig('columns', 'settings').values_at('form_ui', 'ui', 'search_ui').map(&:to_s)
    assert_not_includes Badge.vs_normalized_config.dig('create', 'columns'), 'settings' # (Badge: default config)
    assert_equal 'json', Badge.vs_normalized_config.dig('columns', 'settings', 'form_ui').to_s
  end

  test 'saves the text as JSON, gives it back as a value, refuses text that is not JSON' do
    assert_equal 201, create(name: 'Tuned', settings: "{\n  \"volume\": 7,\n  \"tags\": [\"a\", \"b\"]\n}").status
    gadget = Gadget.find_by!(name: 'Tuned')
    assert_equal({ 'volume' => 7, 'tags' => %w[a b] }, gadget.settings)
    form = scaffold(:get, "/en/gadgets/#{gadget.id}/edit").body.dig('_panel_', 'components').find { |c| c['column'] == 'settings' }
    assert_equal [ 'json', { 'volume' => 7, 'tags' => %w[a b] } ], form.values_at('ui', 'value')
    result = scaffold(:put, "/en/gadgets/#{gadget.id}", { settings: '{"volume": 7,', lock_version: gadget.lock_version })
    assert_equal [ 406, [ 'Not valid JSON' ] ], [ result.status, result.body.dig('errors', 'settings') ]
    assert_equal 200, scaffold(:put, "/en/gadgets/#{gadget.id}", { settings: '', lock_version: gadget.reload.lock_version }).status
    assert_nil gadget.reload.settings
    assert_equal 201, create(name: 'Api', settings: { 'level' => 2 }).status # an API may send the value itself
    assert_equal({ 'level' => 2 }, Gadget.find_by!(name: 'Api').settings)
  end

  test 'searched as its text' do
    create(name: 'Loud', settings: '{"volume": 11}')
    create(name: 'Quiet', settings: '{"volume": 1}')
    params = { _searching_: { text: '', columns: { 'settings' => { 'operator' => 'contains', 'value1' => '11' } } } }
    assert_equal [ 'Loud' ], items(scaffold(:get, '/en/gadgets', params)).map { |i| i.dig('name', 'value') }
  end
end
