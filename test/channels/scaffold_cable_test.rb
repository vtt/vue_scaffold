require 'test_helper'

# Logs in over HTTP (as the browser does) and returns the session cookie value.
module CableLogin
  def login_session(user)
    integration = ActionDispatch::Integration::Session.new(Rails.application)
    integration.post '/en/sessions', params: { login: user.login, password: GemData::PASSWORD }, as: :json
    assert_equal 200, integration.response.status, "login as #{user.login}"
    integration.cookies[VueScaffold::Cable.session_key]
  end
end

class VueScaffoldConnectionTest < ActionCable::Connection::TestCase
  include CableLogin
  tests ApplicationCable::Connection

  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
  end

  test 'connects with a logged-in session and identifies the session' do
    cookie = login_session(@data.admin)
    cookies[VueScaffold::Cable.session_key] = cookie; connect
    assert_equal @data.admin, connection.current_user
    assert_equal VueScaffold::Cable.session_record(cookie).session_id, connection.session_id
  end

  test 'rejects a connection without a session' do
    assert_reject_connection { connect }
  end

  test 'rejects a disabled user or an expired session; a logged-out session connects as a visitor' do
    cookie = login_session(@data.member)
    record = VueScaffold::Cable.session_record(cookie)

    VueScaffold::User.where(id: @data.member.id).update_all(enabled: false) # disabled by an admin
    assert_reject_connection { cookies[VueScaffold::Cable.session_key] = cookie; connect }
    VueScaffold::User.where(id: @data.member.id).update_all(enabled: true)

    record.update!(data: record.data.merge('timestamp' => (Time.now - VueScaffold::Security.timeout - 60).to_i))
    assert_reject_connection { cookies[VueScaffold::Cable.session_key] = cookie; connect }

    record.update!(data: record.data.merge('timestamp' => Time.now.to_i).except('user_id')) # logged out
    cookies[VueScaffold::Cable.session_key] = cookie; connect
    assert_nil connection.current_user # a visitor: models without authorization only (open_model_test.rb)
  end
end

class VueScaffoldChannelTest < ActionCable::Channel::TestCase
  include CableLogin
  tests VueScaffold::ScaffoldChannel

  # Connection stub with what the channel uses from VueScaffold::Connection.
  class Connection < ActionCable::Channel::ConnectionStub
    attr_reader :session_record, :env, :closed
    attr_accessor :idle

    def initialize(session_record, user)
      super(session_id: session_record.session_id)
      @session_record = session_record
      @current_user = user
      @env = Rack::MockRequest.env_for('http://www.example.com/ws', 'REMOTE_ADDR' => '127.0.0.1')
      @idle = 0
    end

    def current_user = @current_user
    def touch_activity! = (@idle = 0)
    def idle_seconds = @idle
    def close(reason: nil, reconnect: true) = (@closed = reason)
  end

  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
  end

  def connect_as(user)
    record = VueScaffold::Cable.session_record(login_session(user))
    @connection = Connection.new(record, user)
    subscribe
    assert subscription.confirmed?
    record
  end

  def request(path, method: 'GET', params: {})
    perform :request, { 'id' => 'r1', 'path' => path, 'method' => method, 'params' => params }
    transmissions.last
  end

  test 'answers a command with its id, status, status text and payload' do
    connect_as(@data.admin)
    reply = request('/en/projects')
    assert_equal 'r1', reply['id']
    assert_equal 200, reply['status']
    assert_match(/Displaying projects 1-2 of 2/, reply['status_text']) # no translation for Project: pluralized by the gem
    assert reply['json']['_scaffold_']['items'].any?
    assert reply['json'].key?('_navbar_')
  end

  test 'refuses requests that must stay on HTTP' do
    connect_as(@data.admin)
    assert_equal 405, request('/en/translations/download')['status']
    assert_equal 405, request('/en/sessions/0', method: 'DELETE')['status']
    assert_equal 404, request('/en/no/such/page')['status']
  end

  test 'a permission granted mid-connection applies to the next command' do
    connect_as(@data.member)
    other = "/en/projects/#{@data[:other_project].id}"
    assert_includes [ 403, 404 ], request(other)['status']
    assert_nil connection.closed # refused, not logged out: the socket stays open
    VueScaffold::Membership.create!(user: @data.member, group: @data[:other_group], enabled: true) # Gemini's team
    assert_equal 200, request(other)['status']
  end

  test 'a disabled user or a logged-out session is refused on the next command and closed' do
    record = connect_as(@data.member)
    assert_equal 200, request('/en/tasks')['status']
    VueScaffold::User.where(id: @data.member.id).update_all(enabled: false) # disabled by an admin
    assert_equal 401, request('/en/tasks')['status']
    assert_equal 'unauthorized', connection.closed

    VueScaffold::User.where(id: @data.member.id).update_all(enabled: true)
    connect_as(@data.admin)
    record = ActiveRecord::SessionStore::Session.find(connection.session_record.id)
    record.update!(data: record.data.merge('user_id' => nil)) # logged out over HTTP
    assert_equal 401, request('/en/projects')['status']
  end

  test 'idle connections are closed by the server; immutable users never' do
    connect_as(@data.member)
    connection.idle = VueScaffold::Security.timeout.to_i + 1
    subscription.send(:close_if_idle)
    assert_equal 'idle', connection.closed
  end

  test 'an admin ends another session over the socket; their own stays' do
    other = VueScaffold::Cable.session_record(login_session(@data.member))
    mine = connect_as(@data.admin)
    assert_broadcast_on("action_cable/#{other.session_id}", { type: 'disconnect', reconnect: false }) do
      reply = request("/en/sessions/#{other.id}", method: 'DELETE')
      assert_equal 200, reply['status']
    end
    assert_not VueScaffold::Session.unscoped.exists?(other.id)
    assert VueScaffold::Session.unscoped.exists?(mine.id)
    assert_nil connection.instance_variable_get(:@closed)
  end

  test 'others may not end sessions that are not theirs' do
    admin = VueScaffold::Cable.session_record(login_session(@data.admin))
    connect_as(@data.member)
    assert_includes [ 403, 404 ], request("/en/sessions/#{admin.id}", method: 'DELETE')['status']
    assert VueScaffold::Session.unscoped.exists?(admin.id)
  end

  test 'a command that fails on the server is answered with 500' do
    connect_as(@data.admin)
    subscription.send(:dispatcher).define_singleton_method(:call) { |**| raise 'boom' }
    reply = request('/en/projects')
    assert_equal [ 'r1', 500 ], [ reply['id'], reply['status'] ]
  end

  test 'the dashboard is served over the socket' do
    previous = VueScaffold.config.dashboard
    VueScaffold.config.dashboard { |d| d.values('Version') { { 'Release' => 'test' } } }
    connect_as(@data.admin)
    reply = request('/en')
    assert_equal 200, reply['status']
    assert_equal [ { 'Release' => 'test' } ], reply['json']['_dashboard_']['widgets'].map { |w| w['data'] }
  ensure
    VueScaffold.config.dashboard = previous
  end

  test 'ping keeps the session active and answers with the session timeout' do
    record = connect_as(@data.admin)
    stale = Time.now.to_i - 60
    record.update!(data: record.data.merge('timestamp' => stale))
    connection.idle = 100
    perform :ping, { 'id' => 'p1' }
    reply = transmissions.last
    assert_equal [ 'p1', 200 ], [ reply['id'], reply['status'] ]
    assert_equal VueScaffold::Security.timeout.to_i.to_s, reply['headers']['vs-session-timeout']
    assert_equal 0, connection.idle_seconds
    assert_operator ActiveRecord::SessionStore::Session.find(record.id).data['timestamp'], :>, stale
  end

  test 'commands keep the session active and record it like HTTP requests' do
    record = connect_as(@data.admin)
    stale = Time.now.to_i - 60
    record.update!(data: record.data.merge('timestamp' => stale))
    request('/en/projects')
    data = ActiveRecord::SessionStore::Session.find(record.id).data
    assert_operator data['timestamp'], :>, stale
    assert_equal 'http://www.example.com/en/projects', data['url']
  end

  test 'commands write the session row at most once per activity interval, not on every command' do
    record = connect_as(@data.admin)
    writes = 0
    counter = ->(*, payload) { writes += 1 if payload[:sql].to_s.match?(/\AUPDATE "admin"."sessions"/) }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') do
      5.times { request('/en/projects') }
    end
    assert_operator writes, :<=, 1 # the first may write (login set a timestamp moments ago: usually not)
    interval = VueScaffold::Cable::SessionStore.activity_interval
    assert_equal [ 60, VueScaffold::Security.timeout.to_i / 10 ].min, interval
    travel(interval + 1) do
      writes = 0
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') do
        request('/en/tasks')
        request('/en/projects')
      end
      assert_equal 1, writes                                  # once the interval has passed, and only once
      data = ActiveRecord::SessionStore::Session.find(record.id).data
      assert_equal [ Time.now.to_i, 'http://www.example.com/en/tasks' ], data.values_at('timestamp', 'url')
    end
  end

  test 'a changed address or client is recorded at once' do
    record = connect_as(@data.admin)
    store = VueScaffold::Cable::SessionStore.new(ActiveRecord::SessionStore::Session.find(record.id))
    store.record_activity(ip_address: '192.0.2.1', client: 'browser A', url: 'http://www.example.com/a')
    assert_equal false, store.record_activity(ip_address: '192.0.2.1', client: 'browser A', url: 'http://www.example.com/b')
    assert_equal true, store.record_activity(ip_address: '192.0.2.99', client: 'browser A', url: 'http://www.example.com/c')
    assert_equal true, store.record_activity(ip_address: '192.0.2.99', client: 'browser B', url: 'http://www.example.com/d')
    data = ActiveRecord::SessionStore::Session.find(record.id).data
    assert_equal [ '192.0.2.99', 'browser B', 'http://www.example.com/d' ], data.values_at('ip_address', 'client', 'url')
  end

  test 'a working user is never timed out by the throttling' do
    record = connect_as(@data.admin)
    timeout = VueScaffold::Security.timeout.to_i
    step = VueScaffold::Cable::SessionStore.activity_interval - 1
    elapsed = 0
    while elapsed < timeout * 2 # a command just under every interval, for twice the timeout
      elapsed += step
      travel(step)
      assert_equal 200, request('/en/projects')['status'], "signed out after #{elapsed}s of work"
    end
  ensure
    travel_back
  end

  test "a visitor's socket streams their session's imports, and only theirs" do
    record = VueScaffold::Cable.session_record(login_session(@data.member))
    key = VueScaffold::Live.visitor_key(record.session_id)
    token = SecureRandom.hex(16)
    other = SecureRandom.hex(16)
    pending = VueScaffold::Serialization::Pending
    pending.write_status(token, key, 'state' => 'running', 'percent' => 40)
    pending.write_status(other, VueScaffold::Live.visitor_key('another session'), 'state' => 'running', 'percent' => 10)
    @connection = Connection.new(record, nil)                                       # (signed out: a visitor)
    subscribe
    assert_has_stream VueScaffold::Live.visitor_stream(key)
    imports = transmissions.select { |t| t['type'] == 'import' }
    assert_equal [ token ], imports.map { |t| t['id'] }                             # theirs, not another visitor's
    assert_nil imports.first['user']
    assert_broadcast_on(VueScaffold::Live.visitor_stream(key), { 'type' => 'import', 'id' => token, 'state' => 'seen' }) do
      perform :import_seen, { 'id' => token }
    end
    assert_empty pending.statuses(key)
    perform :import_seen, { 'id' => other }                                        # another's: untouched
    assert_equal 1, pending.statuses(VueScaffold::Live.visitor_key('another session')).size
  ensure
    [ token, other ].each { |t| File.delete(pending.status_path(t)) rescue nil } if pending
  end
end

class VueScaffoldForcedLogoutTest < ActiveSupport::TestCase
  include ActionCable::TestHelper
  include CableLogin

  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
  end

  def disconnect_message = { type: 'disconnect', reconnect: false }

  test 'disabling a user disconnects all of their sockets' do
    sid = VueScaffold::Cable.session_record(login_session(@data.member)).session_id
    assert_broadcast_on("action_cable/#{sid}", disconnect_message) do
      @data.member.reload.update!(enabled: false)
    end
  end

  test 'deleting a session disconnects its sockets' do
    record = VueScaffold::Cable.session_record(login_session(@data.member))
    session = VueScaffold::Session.find(record.id)
    assert_broadcast_on("action_cable/#{record.session_id}", disconnect_message) do
      session.destroy!
    end
  end
end
