require 'test_helper'

# Searching the new types: a range contains a value or overlaps a span; an
# array has an item (of its type) or holds text; a file is there or not.
class TypedSearchTest < ScaffoldTestCase
  setup { sign_in(data.admin) }

  def search(model_path, by, operator, value1 = '', value2 = '')
    params = { _searching_: { text: '', columns: { by => { 'operator' => operator, 'value1' => value1, 'value2' => value2 } } } }
    items(scaffold(:get, model_path, params)).map { |i| i.dig('name', 'value') }.sort
  end

  test 'ranges: contains a value, overlaps a span (either end open)' do
    assert_equal 'range', Badge.vs_normalized_config.dig('columns', 'ages', 'search_ui').to_s
    Badge.create!(name: 'Young', ages: 1..17, period: Date.new(2026, 1, 1)..Date.new(2026, 1, 31), window: Time.utc(2026, 1, 1, 9)...Time.utc(2026, 1, 1, 17))
    Badge.create!(name: 'Grown', ages: 18..64, period: Date.new(2026, 3, 1)..)
    assert_equal [ 'Young' ], search('/en/badges', 'ages', 'range_contains', '17')
    assert_equal [ 'Grown' ], search('/en/badges', 'ages', 'range_contains', '18')
    assert_equal %w[Grown Young], search('/en/badges', 'ages', 'range_overlaps', '10', '20')
    assert_equal [ 'Grown' ], search('/en/badges', 'period', 'range_overlaps', '2027-01-01', '') # open to: from then on
    assert_equal [ 'Young' ], search('/en/badges', 'period', 'range_contains', '2026-01-15')
    assert_equal [ 'Young' ], search('/en/badges', 'window', 'range_contains', '2026-01-01T12:00:00.000Z')
    assert_equal [ 'Grown' ], search('/en/badges', 'window', 'is_null')
  end

  test 'arrays: has an item of its type, has none, or holds text' do
    assert_equal 'array', Badge.vs_normalized_config.dig('columns', 'moods', 'search_ui').to_s
    Badge.create!(name: 'Happy', moods: %w[happy ok], days: [ Date.new(2026, 1, 5) ], hosts: [ '10.0.0.1' ], moments: [ Time.utc(2026, 1, 5, 10, 30, 15) ])
    Badge.create!(name: 'Sad', moods: %w[sad], days: [ Date.new(2026, 2, 1) ])
    assert_equal [ 'Happy' ], search('/en/badges', 'moods', 'has_item', 'happy')
    assert_equal [ 'Sad' ], search('/en/badges', 'moods', 'not_has_item', 'happy')
    assert_equal [ 'Sad' ], search('/en/badges', 'days', 'has_item', '2026-02-01')
    assert_equal [ 'Happy' ], search('/en/badges', 'hosts', 'has_item', '10.0.0.1')
    assert_equal [ 'Happy' ], search('/en/badges', 'moments', 'has_item', '2026-01-05T10:30:00.000Z') # an item in that minute
    assert_equal [ 'Happy' ], search('/en/badges', 'moods', 'contains', 'app') # its items as text
  end

  test 'files: has one, or none' do
    assert_equal 'file', Badge.vs_normalized_config.dig('columns', 'image', 'search_ui').to_s
    with = Badge.create!(name: 'Pictured')
    VueScaffold::Attachments.assign(with, :image, { 'filename' => 'a.png', 'bytes' => 'x' })
    with.save!
    Badge.create!(name: 'Plain')
    assert_equal [ 'Pictured' ], search('/en/badges', 'image', 'is_not_null')
    assert_equal [ 'Plain' ], search('/en/badges', 'image', 'is_null')
    assert_not_includes Badge.vs_normalized_config.dig('search', 'text').map(&:to_s), 'image'
  end
end
