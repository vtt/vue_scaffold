require 'test_helper'

# Inputs by column type: Rails enums as selects, durations (seconds, or an
# interval) in hours, minutes and seconds, and values with a format of their
# own (IP and network addresses, MAC addresses, UUIDs, web addresses, phone
# numbers, colors), checked on save with a clear message.
class ColumnFormatsTest < ScaffoldTestCase
  setup { sign_in(data.admin) }

  def columns = scaffold(:get, '/en/gadgets').body.dig('_scaffold_', 'config', 'columns')
  def create(attrs) = scaffold(:post, '/en/gadgets', { name: 'Widget' }.merge(attrs))
  def search(by, operator, value1, value2 = nil)
    params = { _searching_: { text: '', columns: { by => { 'operator' => operator, 'value1' => value1, 'value2' => value2 }.compact } } }
    items(scaffold(:get, '/en/gadgets', params)).map { |i| i.dig('name', 'value') }
  end

  test 'a Rails enum is a select of its keys, labeled, saved and searched by key' do
    status = columns['status']
    assert_equal [ 'select', 'select' ], status.values_at('ui', 'search_ui')
    assert_equal({ 'draft' => 'Draft', 'active' => 'Active', 'retired' => 'Retired' }, status.dig('options', 'select'))
    assert_equal({ 'small' => 'Small', 'large' => 'Large' }, columns['size'].dig('options', 'select'))
    assert_equal 201, create(name: 'One', status: 'active', size: 'large').status
    gadget = Gadget.find_by!(name: 'One')
    assert_equal [ 'active', 'large' ], [ gadget.status, gadget.size ]
    assert_equal 'active', items(scaffold(:get, '/en/gadgets')).find { |i| i['id'] == gadget.id }.dig('status', 'value') # the key; the client shows its label
    create(name: 'Two', status: 'draft')
    assert_equal [ 'One' ], search('status', 'equals', 'active')
    assert_equal [ 'One' ], search('size', 'equals', 'large')
  end

  test 'durations: seconds and intervals in hours, minutes and seconds, searched in seconds' do
    assert_equal %w[duration duration], columns['estimate'].values_at('ui', 'search_ui')
    assert_equal %w[duration duration], columns['spent'].values_at('ui', 'search_ui')
    assert_equal 201, create(name: 'Long', estimate: 5400, spent: 3725).status
    create(name: 'Short', estimate: 60, spent: 30)
    long = Gadget.find_by!(name: 'Long')
    assert_equal [ 5400, 3725 ], [ long.estimate, long.spent.to_i ]
    form = scaffold(:get, "/en/gadgets/#{long.id}/edit").body.dig('_panel_', 'components').to_h { |c| [ c['column'], c['value'] ] }
    assert_equal [ 5400, 3725 ], [ form['estimate'], form['spent'].to_i ]
    assert_equal [ 'Long' ], search('estimate', 'gte', '1:00:00')
    assert_equal [ 'Long' ], search('spent', 'between', '1:00:00', '2:00:00')
  end

  test 'formats are checked on save, with a message the form shows' do
    assert_equal 'inet', columns['address'].dig('options', 'format')
    assert_equal %w[cidr macaddr uuid], [ columns['network'], columns['mac'], columns['token'] ].map { |c| c.dig('options', 'format') }
    good = { address: '192.168.1.5', network: '10.0.0.0/8', mac: '08:00:2b:01:02:03', token: '0195f3a2-6b1c-7d4e-8f90-123456789abc',
             website: 'https://example.org/page', phone: '+1 (555) 010-2000', color: '#1a2b3c' }
    assert_equal 201, create(good).status
    assert_equal IPAddr.new('192.168.1.5'), Gadget.last.address
    bad = { address: '192.168.1.500', network: '10.0.0.5/8', mac: '08:00:2b', token: 'not-a-uuid', website: 'example.org', phone: 'call me', color: 'red' }
    result = create(bad)
    assert_equal 406, result.status
    assert_equal bad.keys.map(&:to_s).sort, result.body['errors'].keys.sort
    assert_equal [ 'Not an IP address (e.g. 192.168.1.5 or 2001:db8::1)' ], result.body.dig('errors', 'address')
    assert_equal 201, create(address: '2001:db8::1', network: '2001:db8::/32').status
    gadget = Gadget.last
    assert_equal 406, scaffold(:put, "/en/gadgets/#{gadget.id}", { website: 'ftp://nope', lock_version: gadget.lock_version }).status # updates too
  end
end
