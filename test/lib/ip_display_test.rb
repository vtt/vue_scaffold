require 'test_helper'

# Where a user was: the place config.ip2location finds, else the IP address, but never
# loopback or invalid text.
class IpDisplayTest < ActiveSupport::TestCase
  test 'displayable IP addresses' do
    assert_nil VueScaffold.displayable_ip('::1')
    assert_nil VueScaffold.displayable_ip('127.0.0.1')
    assert_nil VueScaffold.displayable_ip('')
    assert_nil VueScaffold.displayable_ip(nil)
    assert_nil VueScaffold.displayable_ip('INVALID IP ADDRESS')
    assert_equal '192.168.1.5', VueScaffold.displayable_ip('192.168.1.5')
    assert_equal '10.0.0.1', VueScaffold.displayable_ip('::ffff:10.0.0.1')
    assert_equal '2001:db8::1', VueScaffold.displayable_ip('2001:db8::1')
  end

  test 'the audit Location column: the place, else the IP, else empty' do
    columns = Object.new.extend(VueScaffold::Audit::ScaffoldColumns)
    show = ->(attrs) { columns.audit_location_column(VueScaffold::Audit.new(attrs), {})[:value] }
    assert_equal 'Vancouver, British Columbia (CA)', show.(location: 'Vancouver, British Columbia (CA)', ip_address: '1.2.3.4')
    assert_equal '192.168.1.5', show.(ip_address: '192.168.1.5')
    assert_equal '', show.(ip_address: '::1')
    assert_equal '', show.(ip_address: nil)
    assert_equal '10.1.1.1', show.(meta: { 'ip_address' => '10.1.1.1' })
  end
end
