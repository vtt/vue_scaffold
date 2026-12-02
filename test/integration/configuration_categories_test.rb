require 'test_helper'

# Configuration settings have a category (boolean, integer, float, string,
# json): the value is checked against it and stored in a standard form, the
# reading helpers create settings in the right category, and the edit form
# shows the input for it (also when the category changes in the form).
class ConfigurationCategoriesTest < ScaffoldTestCase
  def path = '/en/configurations'

  def setting(category, value)
    VueScaffold::Configuration.new(name: "test_#{SecureRandom.hex(4)}", category: category, value: value)
  end

  def value_input(result)
    result.body.dig('_panel_', 'components').find { |c| c['column'] == 'value' }
  end

  test 'values are checked against the category and stored in a standard form' do
    {
      [ 'boolean', 'Yes' ] => 'true', [ 'boolean', 'off' ] => 'false', [ 'boolean', '' ] => 'false',
      [ 'integer', ' 42 ' ] => '42', [ 'integer', '-7' ] => '-7',
      [ 'float', '1.5' ] => '1.5', [ 'float', '3' ] => '3.0',
      [ 'json', '{"a":[1,2]}' ] => "{\n  \"a\": [\n    1,\n    2\n  ]\n}",
      [ 'string', '  anything at all ' ] => 'anything at all'
    }.each do |(category, value), stored|
      config = setting(category, value)
      assert config.valid?, "#{category} #{value.inspect}: #{config.errors.full_messages}"
      assert_equal stored, config.value, "#{category} #{value.inspect}"
    end
  end

  test 'a value that does not fit its category is refused' do
    [ %w[boolean maybe], %w[integer 1.5], %w[integer twelve], %w[float abc], [ 'json', '{a: 1}' ] ].each do |category, value|
      config = setting(category, value)
      assert_not config.valid?, "#{category} #{value.inspect} should be refused"
      assert_match(/is not a valid/, config.errors[:value].join, category)
    end
    assert_not setting('date', '2026-01-01').valid? # not a category
  end

  test 'typed values' do
    assert_equal true, setting('boolean', 'yes').tap(&:valid?).typed_value
    assert_equal 42, setting('integer', '42').typed_value
    assert_equal 1.5, setting('float', '1.5').typed_value
    assert_equal({ 'a' => 1 }, setting('json', '{"a":1}').typed_value)
  end

  test 'settings read for the first time are created in the category of their helper or default' do
    assert_equal 30, VueScaffold::Configuration.int('test_int', 30)
    assert_equal true, VueScaffold::Configuration.boolean('test_bool', true)
    assert_equal 0.25, VueScaffold::Configuration.float('test_float', 0.25)
    assert_equal({ 'x' => [ 1 ] }, VueScaffold::Configuration.json('test_json', { 'x' => [ 1 ] }))
    assert_equal 'hello', VueScaffold::Configuration['test_string', 'hello']
    assert_equal '5', VueScaffold::Configuration['test_default_int', 5]
    expected = { 'test_int' => 'integer', 'test_bool' => 'boolean', 'test_float' => 'float', 'test_json' => 'json',
                 'test_string' => 'string', 'test_default_int' => 'integer' }
    assert_equal expected, VueScaffold::Configuration.unscoped.where(name: expected.keys).pluck(:name, :category).to_h
  end

  test 'the edit form shows the input for the category, and follows a change of category' do
    sign_in(data.admin)
    { 'boolean' => [ 'true', 'checkbox', true ], 'integer' => [ '12', 'integer', 12 ], 'float' => [ '0.5', 'decimal', 0.5 ],
      'string' => [ 'text', 'text', 'text' ], 'json' => [ '[1]', 'text', "[\n  1\n]" ] }.each do |category, (value, ui, shown)|
      config = VueScaffold::Configuration.create!(name: "form_#{category}", category: category, value: value)
      input = value_input(scaffold(:get, "#{path}/#{config.id}/edit"))
      assert_equal [ ui, shown ], [ input['ui'], input['value'] ], category
    end
    # the form changes category: drawn again with the new input
    config = VueScaffold::Configuration.find_by!(name: 'form_string')
    input = value_input(scaffold(:get, "#{path}/#{config.id}/edit", { _refresh_: { category: { value: 'boolean' }, value: { value: 'yes' } } }))
    assert_equal [ 'checkbox', true ], [ input['ui'], input['value'] ]
    input = value_input(scaffold(:get, "#{path}/new", { _refresh_: { category: { value: 'integer' }, value: { value: 'abc' } } }))
    assert_equal [ 'integer', nil ], [ input['ui'], input['value'] ] # not a number: empty
  end

  test 'saving through the scaffold: refused when the value does not fit, stored normalized when it does' do
    sign_in(data.admin)
    result = scaffold(:post, path, { name: 'new_limit', category: 'integer', value: 'ten' })
    assert_equal 406, result.status # the scaffold's answer for validation errors
    assert_match(/is not a valid integer value/, result.body.dig('errors', 'value').to_s)
    assert_equal 201, scaffold(:post, path, { name: 'new_limit', category: 'integer', value: '10' }).status
    config = VueScaffold::Configuration.find_by!(name: 'new_limit')
    assert_equal %w[integer 10], [ config.category, config.value ]
    assert_equal 200, scaffold(:put, "#{path}/#{config.id}", { category: 'boolean', value: 'true', lock_version: config.lock_version }).status
    assert_equal %w[boolean true], config.reload.then { |c| [ c.category, c.value ] }
  end
end
