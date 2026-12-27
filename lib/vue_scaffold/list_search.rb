# A list opened already searched: d.scaffold's search: and a menu entry's
# (VueScaffold::Menus), in the advanced search's own shape, the one the
# client sends as _searching_ (and Reset clears).
#
#   { mine: 'yes' }                                         # equal
#   { created_at: { operator: 'range', value1: '2026-01-01', value2: '2026-12-31' } }
#
# Each key a search column of the model's list.
module VueScaffold::ListSearch
  KEYS = %w[operator value1 value2 unit].freeze

  module_function

  # { columns: { column => { 'operator', 'value1', ... } } }, or nil for none
  def searching(search)
    columns = columns(search)
    columns && { columns: columns }
  end

  # { column => { 'operator' => ..., 'value1' => ... } } (strings), or nil;
  # ArgumentError when it isn't a search (a value that's a list, a key that
  # isn't one of KEYS)
  def columns(search)
    return nil if search.blank?
    raise ArgumentError, "a search is { column => value }, not #{search.class}" unless search.is_a?(Hash)
    search.to_h do |column, value|
      raise ArgumentError, "search column #{column.inspect}: not a name" unless column.is_a?(String) || column.is_a?(Symbol)
      [ column.to_s, condition(column, value) ]
    end
  end

  def condition(column, value)
    case value
    when Hash
      condition = value.to_h { |key, v| [ key.to_s, scalar!(column, v) ] }
      unknown = condition.keys - KEYS
      raise ArgumentError, "search column #{column}: #{unknown.join(', ')} isn't one of #{KEYS.join(', ')}" if unknown.any?
      { 'operator' => 'eq' }.merge(condition)
    else
      { 'operator' => 'eq', 'value1' => scalar!(column, value) }
    end
  end

  def scalar!(column, value)
    raise ArgumentError, "search column #{column}: a value is a string, number or true/false, not #{value.class}" unless value.nil? || value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false
    value.to_s
  end
end
