require 'test_helper'

# Exports and imports by visitors: as the Anonymous group's grants allow
# (serialize / deserialize, like any group's). A visitor's import belongs to
# their session: its upload, its progress and its result are theirs only.
class VisitorSerializationTest < ScaffoldTestCase
  include ActiveJob::TestHelper

  def project = data[:project]
  def grant(name, item = Project) = VueScaffold::Permission.create!(group_id: VueScaffold::Models::Group::ANONYMOUS_ID, name: name, item_type: item.name, permissible_self: true, permissible_descendants: true, enabled: true)

  def visit! = (get '/en/projects'; self)   # (a session of their own: the cookie)
  def session_key = VueScaffold::Live.visitor_key(VueScaffold::Session.order(:updated_at).last&.session_id)

  def queue(file)
    upload = Tempfile.new([ 'export', '.vsdump' ]); upload.binmode; upload.write(file); upload.close
    post '/en/projects/deserialize_overwrite', params: { files: [ Rack::Test::UploadedFile.new(upload.path, 'application/octet-stream') ] }
    response.parsed_body.dig('_import_', 'id')
  ensure
    upload&.unlink
  end

  def signals = ActionCable.server.pubsub.instance_variable_get(:@channels_data).to_h

  setup do
    VueScaffold::Group.ensure_anonymous!
    sign_in(data.admin)
    get "/en/projects/#{project.id}/serialize"
    @file = response.body
    delete '/en/sessions/current' rescue nil
    reset!
  end

  test 'nothing granted: no export, no import' do
    visit!
    get "/en/projects/#{project.id}/serialize"
    assert_not_equal 200, response.status
    assert_nil queue(@file)
    assert_empty VueScaffold::Serialization::Pending.statuses(session_key)
  end

  test "granted: a visitor exports and imports; the progress goes to their session's stream, nobody else's" do
    %w[read serialize deserialize update create].each { |name| grant(name) }
    grant('read', Task); grant('create', Task); grant('update', Task)
    visit!
    get "/en/projects/#{project.id}/serialize"
    assert_response :ok
    VueScaffold::Replication::WriteCheck.unchecked { project.update_columns(name: 'Renamed since the export') } # (the import: a change to write back)
    token = queue(@file)
    assert token
    key = session_key
    assert_equal [ 'queued' ], VueScaffold::Serialization::Pending.statuses(key).map { |s| s['state'] }
    perform_enqueued_jobs(only: VueScaffold::ImportJob)
    done = signals[VueScaffold::Live.visitor_stream(key)].to_a.map { |m| JSON.parse(m) }.find { |m| m['id'] == token && m['state'] == 'done' }
    assert_equal 'is-success', done&.dig('message', 'css_class'), done.inspect
    assert_empty VueScaffold::Serialization::Pending.statuses(data.admin)          # (not a user's)
    assert_empty VueScaffold::Serialization::Pending.statuses(nil)
    audit = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: project.id).order(:created_at).last
    assert audit
    assert_equal 'Apollo', project.reload.name                                    # (overwritten from the file)
    assert_nil audit.operator                                                     # a visitor's write: nobody's, the address only
    assert audit.ip_address.present?
  end

  test "another visitor's session can't see, answer or cancel the upload" do
    %w[read serialize deserialize update create].each { |name| grant(name) }
    visit!
    token = queue(@file)
    first = session_key
    reset!
    visit!
    second = session_key
    assert_not_equal first, second
    assert_empty VueScaffold::Serialization::Pending.statuses(second)
    assert_nil VueScaffold::Serialization::Pending.find(token, user: second, model: Project)
    assert VueScaffold::Serialization::Pending.find(token, user: first, model: Project)
    assert_not VueScaffold::Serialization::Pending.seen!(token, second)
    post '/en/projects/deserialize_overwrite', params: { _upload_: token, _cancel_: '1' }
    assert File.exist?(VueScaffold::Serialization::Pending.path(token))           # (not theirs to cancel)
  end

  test 'the owner keys of users and visitors never meet' do
    pending = VueScaffold::Serialization::Pending
    assert_nil pending.owner_key(nil)
    assert_nil pending.owner_key('')
    assert_nil pending.owner_key(VueScaffold.anonymous)                           # the identity alone: no owner
    assert_equal "visitor:#{data.admin.id}", pending.owner_key(data.admin.id.to_s) # a string is a visitor's key, never a user id
    assert_equal data.admin.id.to_s, pending.owner_key(data.admin)
  end
end
