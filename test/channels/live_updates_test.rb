require 'test_helper'
require_relative 'scaffold_cable_test'

class LiveSignalsTest < ActiveSupport::TestCase
  include ActionCable::TestHelper

  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
  end

  def stream(model) = VueScaffold::Live.stream_for_model(model)

  # Messages broadcast on the streams while the block runs (by count: Rails'
  # block form compares contents, and identical signals are expected here).
  def signals(*models)
    before = models.to_h { |m| [ m, broadcasts(stream(m)).size ] }
    yield
    models.to_h { |m| [ m, broadcasts(stream(m))[before[m]..].map { |json| JSON.parse(json) } ] }
  end

  test 'creating, updating and deleting a record signals its model and its parents' do
    project = @data[:project]
    sent = signals('Task', 'Project') { @task = Task.create!(project: project, name: 'Dock') }
    assert_equal [ { 'type' => 'change', 'model' => 'Task', 'id' => @task.id, 'action' => 'created', 'by' => nil, 'view' => nil } ], sent['Task']
    assert_equal [ { 'type' => 'change', 'model' => 'Project', 'id' => project.id, 'action' => 'related', 'by' => nil, 'view' => nil } ], sent['Project']
    assert_broadcast_on(stream('Task'), { type: 'change', model: 'Task', id: @task.id, action: 'updated', by: nil, view: nil }) do
      @task.update!(done: true)
    end
    assert_broadcast_on(stream('Project'), { type: 'change', model: 'Project', id: project.id, action: 'related', by: nil, view: nil }) do
      @task.destroy!
    end
  end

  test 'moving a record to another parent signals both parents' do
    task = @data[:task]
    other = @data[:other_project]
    assert_broadcast_on(stream('Project'), { type: 'change', model: 'Project', id: other.id, action: 'related', by: nil, view: nil }) do
      assert_broadcast_on(stream('Project'), { type: 'change', model: 'Project', id: @data[:project].id, action: 'related', by: nil, view: nil }) do
        task.update!(project: other)
      end
    end
  end

  test 'changes made during a request carry the session token' do
    session = { 'x' => 1 }
    def session.id = Rack::Session::SessionId.new('public-id')
    VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: session, user: @data.admin) do
      token = VueScaffold::Live.current_token
      assert_equal VueScaffold::Live.session_token(Rack::Session::SessionId.new('public-id').private_id), token
      assert_broadcast_on(stream('Task'), { type: 'change', model: 'Task', id: @data[:task].id, action: 'updated', by: token, view: nil }) do
        @data[:task].update!(name: 'Renamed')
      end
      # an HTTP-only action (an import) from a screen: its vs-id (RequestContext)
      VueScaffold::Live.with_origin(nil, 'list-2') do
        assert_broadcast_on(stream('Task'), { type: 'change', model: 'Task', id: @data[:task].id, action: 'updated', by: token, view: 'list-2' }) do
          @data[:task].update!(name: 'Imported')
        end
      end
    end
  end

  test 'a membership change tells the user their permissions changed' do
    user = @data.member
    group = @data[:other_group]
    assert_broadcast_on(VueScaffold::ScaffoldChannel.broadcasting_for(user), { type: 'permissions' }) do
      VueScaffold::Membership.create!(user: user, group: group, enabled: true)
    end
  end
end

class LiveWatchTest < ActionCable::Channel::TestCase
  include CableLogin
  tests VueScaffold::ScaffoldChannel

  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
  end

  def connect_as(user)
    record = VueScaffold::Cable.session_record(login_session(user))
    @connection = VueScaffoldChannelTest::Connection.new(record, user)
    subscribe
    record
  end

  test 'subscribing sends the connection token, and its changes carry it' do
    connect_as(@data.admin)
    hello = transmissions.first
    assert_equal 'hello', hello['type']
    assert_match(/\A\h{16}\z/, hello['by'])
    task = @data[:task]
    # the screen that sent the command (the list that saved it) is named, so
    # it alone skips the signal
    message = { type: 'change', model: 'Task', id: task.id, action: 'updated', by: hello['by'], view: 'list-1' }
    assert_broadcast_on(VueScaffold::Live.stream_for_model('Task'), message) do
      perform :request, { 'id' => 'r', 'path' => "/en/tasks/#{task.id}", 'method' => 'PUT', 'params' => { 'name' => 'Changed' }, 'view' => 'list-1' }
    end
    assert_equal 200, transmissions.last['status']
    # a dialog (the profile form) names no screen: every list showing it refreshes
    message = { type: 'change', model: 'Task', id: task.id, action: 'updated', by: hello['by'], view: nil }
    assert_broadcast_on(VueScaffold::Live.stream_for_model('Task'), message) do
      perform :request, { 'id' => 'r2', 'path' => "/en/tasks/#{task.id}", 'method' => 'PUT', 'params' => { 'name' => 'Again' } }
    end
  end

  test 'watch streams only models the user may list, and stops dropped ones' do
    connect_as(@data.member)
    perform :watch, { 'models' => [ 'Task', 'VueScaffold::Configuration', 'NoSuchModel', 'Kernel' ] }
    assert_has_stream VueScaffold::Live.stream_for_model('Task')
    assert_not_includes subscription.streams, VueScaffold::Live.stream_for_model('VueScaffold::Configuration')
    assert_equal 1, subscription.streams.count { |s| s.start_with?('vue_scaffold:changes:') }

    perform :watch, { 'models' => [ 'Project' ] }
    assert_has_stream VueScaffold::Live.stream_for_model('Project')
    assert_not_includes subscription.streams, VueScaffold::Live.stream_for_model('Task')
  end

  test 'rights that change drop the model streams the user may list no more' do
    connect_as(@data.member)
    perform :watch, { 'models' => [ 'Task' ] }
    assert_has_stream VueScaffold::Live.stream_for_model('Task')
    @data[:membership].update!(enabled: false) # (signals { type: 'permissions' } on the user's stream)
    subscription.send(:user_signal, { 'type' => 'permissions' })
    assert_not_includes subscription.streams, VueScaffold::Live.stream_for_model('Task')
    assert_equal 'permissions', transmissions.last['type'] # (passed on: the client reloads)
  end

  test "a revoked Anonymous grant drops a visitor's model streams (signalled on the settings stream)" do
    VueScaffold::Group.ensure_anonymous!
    grant = VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: 'read', item_type: 'Task', permissible_self: true, enabled: true)
    record = VueScaffold::Cable.session_record(login_session(@data.member))
    record.update!(data: record.data.except('user_id'))                        # (signed out: a visitor)
    @connection = VueScaffoldChannelTest::Connection.new(record, nil)
    subscribe
    assert_has_stream VueScaffold::Live::SETTINGS_STREAM
    perform :watch, { 'models' => [ 'Task' ] }
    assert_has_stream VueScaffold::Live.stream_for_model('Task')
    assert_broadcast_on(VueScaffold::Live::SETTINGS_STREAM, { type: 'permissions' }) { grant.destroy! }
    subscription.send(:user_signal, { 'type' => 'permissions' })              # (what the settings stream's callback runs)
    assert_not_includes subscription.streams, VueScaffold::Live.stream_for_model('Task')
  end

  test 'a site admin simulating someone watches what that user may list' do
    record = connect_as(@data.admin)
    VueScaffold::Cable::SessionStore.new(record).merge!(simulated_user_id: @data.member.id)
    perform :watch, { 'models' => [ 'Task', 'VueScaffold::Configuration' ] }
    assert_has_stream VueScaffold::Live.stream_for_model('Task')
    assert_not_includes subscription.streams, VueScaffold::Live.stream_for_model('VueScaffold::Configuration')
    assert_has_stream VueScaffold::ScaffoldChannel.broadcasting_for(@data.member) # (the simulated user's rights signals, too)
  end

  test "a browser that connects gets the user's imports: running ones, and results not seen yet" do
    begin
      pending = VueScaffold::Serialization::Pending
      pending.write_status('a' * 32, @data.member, state: 'running', percent: 40, records: 4000)
      pending.write_status('b' * 32, @data.member, state: 'done', ok: true, message: { 'label' => 'Import finished', 'text' => 'x', 'css_class' => 'is-success' })
      pending.write_status('c' * 32, @data.admin, state: 'running', percent: 10)   # someone else's
      connect_as(@data.member)
      imports = transmissions.select { |t| t['type'] == 'import' }
      assert_equal [ [ 'a' * 32, 'running', 40 ], [ 'b' * 32, 'done', nil ] ], imports.map { |t| t.values_at('id', 'state', 'percent') }
      assert imports.none? { |t| t.key?('user') }
      # seen in this browser: gone, and the user's other browsers told
      assert_broadcast_on(VueScaffold::ScaffoldChannel.broadcasting_for(@data.member), { type: 'import', id: 'b' * 32, state: 'seen' }) do
        perform :import_seen, { 'id' => 'b' * 32 }
      end
      assert_equal [ 'a' * 32 ], pending.statuses(@data.member).map { |s| s['id'] }
      perform :import_seen, { 'id' => 'c' * 32 }                                   # not theirs: nothing
      assert_equal 1, pending.statuses(@data.admin).size
    ensure
      %w[a c].each { |c| File.delete(pending.status_path(c * 32)) rescue nil }
    end
  end
end
