require 'test_helper'

# Values checked before the database sees them, from the schema: varchar(n)
# lengths, decimal(p,s) digits, integer types' ranges; typed array items
# (pickers, formats, an enum's values); ranges (from, to, either open). On
# Badge (default config).
class ColumnLimitsTest < ScaffoldTestCase
  setup { sign_in(data.admin) }

  def options(name) = Badge.vs_normalized_config.dig('columns', name, 'options')
  def create(attrs) = scaffold(:post, '/en/badges', { name: "Badge #{SecureRandom.hex(3)}" }.merge(attrs))
  def errors(attrs) = create(attrs).body['errors']
  def item(badge) = items(scaffold(:get, '/en/badges')).find { |i| i['id'] == badge.id }

  test 'the schema gives the limits: varchar(n) a length, decimal(p,s) its digits, integers their range' do
    assert_equal 10, options('short_code')['maxlength']
    assert_equal({ 'minimum' => -999.99, 'maximum' => 999.99, 'step' => 0.01, 'precision' => 2 }, options('weight').slice('minimum', 'maximum', 'step', 'precision'))
    assert_equal [ -32_768, 32_767 ], options('rank').values_at('minimum', 'maximum')
    assert_equal [ -2_147_483_648, 2_147_483_647 ], options('points').values_at('minimum', 'maximum')
    assert_equal [ 0, 4_294_967_295 ], options('ref').values_at('minimum', 'maximum')
  end

  test 'a value past them gets a message, not a database error' do
    assert_equal [ 'At most 10 characters' ], errors(short_code: 'x' * 11)['short_code']
    assert_equal [ 'At most 999.99' ], errors(weight: '1000')['weight']
    assert_equal [ 'At least -999.99' ], errors(weight: '-1000')['weight']
    assert_equal [ 'At most 32,767' ], errors(rank: '40000')['rank']
    assert_equal [ 'Not a number' ], errors(points: 'many')['points']
    assert_equal 201, create(short_code: 'x' * 10, weight: '999.99', rank: '32767').status
    assert_equal [ 'Not a number' ], errors(weight: '1e3000000000')['weight'] # (formatting it would build 3 GB)
    assert_equal [ 'Not a number' ], errors(amounts: { from: '1e3000000000', to: '' })['amounts']
  end

  test 'typed array items: dates, date-times, an enum, inet; each item checked' do
    assert_equal %w[date datetime select string], %w[days moments moods hosts].map { |c| options(c)['array_of'] }
    assert_equal({ 'sad' => 'Sad', 'ok' => 'Ok', 'happy' => 'Happy' }, options('moods')['select'])
    assert_equal 'inet', options('hosts')['format']
    assert_equal 201, create(name: 'Typed', days: [ '2026-01-05', '2026-02-01' ], moments: [ '2026-01-05T10:00:00.000Z' ], moods: %w[happy ok], hosts: [ '10.0.0.1', '::1' ]).status
    badge = Badge.find_by!(name: 'Typed')
    assert_equal [ Date.new(2026, 1, 5), Date.new(2026, 2, 1) ], badge.days
    assert_equal [ Time.utc(2026, 1, 5, 10) ], badge.moments
    assert_equal %w[happy ok], badge.moods
    assert_equal [ 'Not one of the choices' ], errors(moods: %w[happy glum])['moods']
    assert_equal [ 'Not an IP address (e.g. 192.168.1.5 or 2001:db8::1)' ], errors(hosts: [ '10.0.0.1', '10.0.0.300' ])['hosts']
  end

  test 'ranges: from and to, either open; a discrete one reads back inclusive' do
    assert_equal %w[integer decimal date datetime], %w[ages amounts period window].map { |c| options(c)['range_of'] }
    assert_equal 'range', Badge.vs_normalized_config.dig('columns', 'ages', 'form_ui').to_s
    result = create(name: 'Ranged', ages: { from: '1', to: '10' }, amounts: { from: '1.5', to: '3', exclusive: true },
                    period: { from: '2026-01-01', to: '' }, window: { from: '', to: '2026-02-01T00:00:00.000Z' })
    assert_equal 201, result.status
    badge = Badge.find_by!(name: 'Ranged')
    assert_equal [ 1...11, BigDecimal('1.5')...BigDecimal('3') ], [ badge.ages, badge.amounts ]
    row = item(badge)
    assert_equal({ 'from' => 1, 'to' => 10, 'exclusive' => false }, row['ages']['value']) # [1,11) is 1 to 10
    assert_equal({ 'from' => '1.5', 'to' => '3.0', 'exclusive' => true }, row['amounts']['value'])
    assert_equal({ 'from' => '2026-01-01', 'to' => nil, 'exclusive' => false }, row['period']['value'])
    assert_equal({ 'from' => nil, 'to' => '2026-02-01T00:00:00.000Z', 'exclusive' => false }, row['window']['value'])
    form = scaffold(:get, "/en/badges/#{badge.id}/edit").body.dig('_panel_', 'components').to_h { |c| [ c['column'], c['value'] ] }
    assert_equal({ 'from' => 1, 'to' => 10, 'exclusive' => false }, form['ages'])
    assert_equal [ 'The end comes before the start' ], errors(ages: { from: '10', to: '1' })['ages']
    assert_equal [ 'Not a number' ], errors(ages: { from: 'one', to: '' })['ages']
    assert_equal 201, create(name: 'Literal', ages: '[5,8)').status # as PostgreSQL writes it (an API)
    assert_equal 5...8, Badge.find_by!(name: 'Literal').ages
    scaffold(:put, "/en/badges/#{badge.id}", { ages: { from: '', to: '' }, lock_version: badge.lock_version })
    assert_nil badge.reload.ages # both ends blank: none
  end

  test 'ranges keep their meaning in JSON (the audit trail, exports)' do
    badge = Badge.create!(name: 'Kept', ages: 1..10, window: Time.utc(2026, 1, 1)..)
    assert_equal '[1,11)', VueScaffold::Attachments.json_value(Badge, 'ages', badge.reload.ages)
    assert_equal '[2026-01-01T00:00:00.000000Z,)', VueScaffold::Attachments.json_value(Badge, 'window', badge.window)
    restored = Badge.new(VueScaffold::Attachments.restore_attributes(Badge, { 'ages' => '[1,11)', 'window' => '[2026-01-01T00:00:00.000000Z,)' }))
    assert_equal [ 1...11, Time.utc(2026, 1, 1) ], [ restored.ages, restored.window.begin ] # (Ruby's "1...11" read back as 0..)
  end
end
