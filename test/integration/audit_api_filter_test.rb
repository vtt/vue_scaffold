require 'test_helper'

# A list's default search (config search defaults): applied when it opens
# afresh (no search sent, not nested), returned as its search (the form shows
# it), changed or cleared like any other. Audits opens without the entries
# made through an API (API: none; tools polling and syncing);
# Further options' API searches them: any, has one, or an endpoint.
class AuditAPIFilterTest < ScaffoldTestCase
  setup do
    sign_in(data.admin)
    @by_hand = VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: data.admin.id, message: 'by hand')
    @by_api = VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: data.admin.id, message: 'by api', api: '/api/v1/things')
  end

  def ids(result) = result.body['_scaffold_']['items'].map { |i| i['id'] }

  test 'Audits opens without what came through an API, its search saying so; asked, only those; cleared, all' do
    opened = scaffold(:get, '/en/audits', { _pagination_: { size: 100 } })
    assert_includes ids(opened), @by_hand.id
    assert_not_includes ids(opened), @by_api.id
    assert_equal({ 'operator' => 'is_null', 'value1' => '', 'value2' => '', 'unit' => 'MB' }, opened.body['_scaffold_']['searching']['columns']['api'])
    assert_includes opened.body['_scaffold_']['config']['search']['optional_columns'], 'api'
    assert opened.body['_scaffold_']['config']['columns']['api']['search_any']                  # (operators: any, none, has one, or which)

    search = ->(operator, value = '') { ids(scaffold(:get, '/en/audits', { _searching_: { columns: { api: { operator: operator, value1: value } }, text: '' }, _pagination_: { size: 100 } })) }
    assert_equal [ true, false ], [ search.('is_not_null').include?(@by_api.id), search.('is_not_null').include?(@by_hand.id) ]
    assert_equal [ true, false ], [ search.('contains', 'v1/thi').include?(@by_api.id), search.('contains', 'v1/thi').include?(@by_hand.id) ]
    assert_equal [ true, true ], [ search.('').include?(@by_api.id), search.('').include?(@by_hand.id) ]   # (any: no condition)

    cleared = scaffold(:get, '/en/audits', { _searching_: { columns: {}, text: '' }, _pagination_: { size: 100 } })
    assert_includes ids(cleared), @by_api.id
    assert_includes ids(cleared), @by_hand.id
  end

  test "a record's own audits (nested): no default, API entries too" do
    nested = scaffold(:get, '/en/audits', { _nesting_: { parent: 'VueScaffold::User', parent_id: data.admin.id, association: 'audits' }, _pagination_: { size: 100 } })
    assert_equal({}, nested.body['_scaffold_']['searching']['columns'])
  end
end
