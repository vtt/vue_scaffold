require 'test_helper'

# PostgreSQL types beyond the common ones, with default config (Badge has no
# vs_config): timestamptz as a date-time, enums as selects, money as a
# decimal, citext as text, xml as long text, bit strings checked, oid as an
# integer; generated columns never written; structured and computed types
# (json, hstore, tsvector, geometry) left out unless configured.
class ColumnTypesTest < ScaffoldTestCase
  setup { sign_in(data.admin) }

  def config = Badge.vs_normalized_config
  def column(name) = config.dig('columns', name)
  def create(attrs) = scaffold(:post, '/en/badges', { name: 'Gold' }.merge(attrs))
  def search(by, operator, value1, value2 = nil)
    params = { _searching_: { text: '', columns: { by => { 'operator' => operator, 'value1' => value1, 'value2' => value2 }.compact } } }
    items(scaffold(:get, '/en/badges', params)).map { |i| i.dig('name', 'value') }
  end

  test 'timestamptz is a date-time, like timestamp' do
    assert_equal %w[datetime datetime datetime], column('awarded_at').values_at('form_ui', 'ui', 'search_ui').map(&:to_s)
    assert_equal 'vs-datetime', column('awarded_at')['css_class']
    assert_equal 201, create(name: 'Early', awarded_at: '2026-01-05T10:00:00.000Z').status
    create(name: 'Late', awarded_at: '2026-06-05T10:00:00.000Z')
    assert_equal Time.utc(2026, 1, 5, 10), Badge.find_by!(name: 'Early').awarded_at
    assert_equal [ 'Early' ], search('awarded_at', 'between', '2026-01-01T00:00', '2026-02-01T00:00')
  end

  test 'a PostgreSQL enum is a select of its values, in order; saved and searched' do
    assert_equal %w[select select], column('mood').values_at('form_ui', 'search_ui').map(&:to_s)
    assert_equal({ 'sad' => 'Sad', 'ok' => 'Ok', 'happy' => 'Happy' }, column('mood').dig('options', 'select'))
    assert_equal 201, create(name: 'Glad', mood: 'happy').status
    create(name: 'Meh', mood: 'ok')
    assert_equal 'happy', Badge.find_by!(name: 'Glad').mood
    assert_equal [ 'Glad' ], search('mood', 'equals', 'happy')
  end

  test 'money is a decimal with 2 places, searched as a number' do
    assert_equal [ 'decimal', 'number', 2 ], [ column('price')['form_ui'].to_s, column('price')['search_ui'].to_s, column('price').dig('options', 'precision') ]
    assert_equal 201, create(name: 'Dear', price: '12.50').status
    create(name: 'Cheap', price: '1.25')
    assert_equal BigDecimal('12.50'), Badge.find_by!(name: 'Dear').price
    assert_equal [ 'Dear' ], search('price', 'gt', '5')
  end

  test 'citext is text (in the text search too), xml long text, oid an integer' do
    assert_equal %w[string string], column('nickname').values_at('form_ui', 'type').map(&:to_s)
    assert_includes config.dig('search', 'text').map(&:to_s), 'nickname'
    assert_equal 'text', column('citation')['form_ui'].to_s
    assert_equal %w[integer number], column('ref').values_at('form_ui', 'search_ui').map(&:to_s)
    create(name: 'Nick', nickname: 'Ace')
    params = { _searching_: { text: 'ace', columns: {} } }
    assert_equal [ 'Nick' ], items(scaffold(:get, '/en/badges', params)).map { |i| i.dig('name', 'value') }
  end

  test 'bit strings: only 0s and 1s, of the length the column takes' do
    assert_equal [ 'bit', 4 ], column('flags')['options'].values_at('format', 'bit_length')
    assert_equal [ 'bit_varying', 8 ], column('code')['options'].values_at('format', 'bit_length')
    assert_equal 201, create(name: 'Bits', flags: '1010', code: '101').status
    assert_equal [ '1010', '101' ], Badge.find_by!(name: 'Bits').values_at(:flags, :code)
    result = create(name: 'Bad', flags: '101', code: '123')
    assert_equal 406, result.status
    assert_equal [ 'Only 0s and 1s, exactly 4 of them' ], result.body.dig('errors', 'flags')
    assert_equal [ 'Only 0s and 1s, at most 8 of them' ], result.body.dig('errors', 'code')
  end

  test 'a generated column is shown, never written' do
    assert column('double_points')['generated']
    assert_not_includes config.dig('create', 'columns'), 'double_points'
    assert_includes config.dig('list', 'columns'), 'double_points'
    assert_equal 201, create(name: 'Gen', points: 3, double_points: 99).status # sent anyway: dropped
    assert_equal 6, Badge.find_by!(name: 'Gen').double_points
  end

  test 'json, hstore, tsvector and geometry are left out unless configured' do
    %w[settings extras search_vector spot].each do |name|
      assert_not_includes config.dig('create', 'columns'), name
      assert_not_includes config.dig('list', 'columns'), name
    end
  end
end
