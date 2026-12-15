require 'test_helper'

# Export and import (backup and restore, format 2) of Serializable models:
# the built-in actions over HTTP, the "serialize" / "deserialize"
# permissions, and the all-or-nothing restore.
class SerializationTest < ScaffoldTestCase
  def project = data[:project]

  # the file as downloaded (its chunks encrypted)
  def export_file(path, params = {})
    get path, params: params
    assert_response :ok
    assert_match(/attachment; filename="projects-.*\.vsdump"/, response.headers['Content-Disposition'])
    response.body
  end

  # with its records decrypted, as a tree (seal writes it back)
  def export(path, params = {}) = unseal(export_file(path, params))

  def import(path, document, params = {}) = import_file(path, document, params)

  def grant(name)
    data[:group].permissions.create!(name: name, item: project, permissible_self: true, permissible_descendants: true)
    bump(data.member)
  end

  test 'export: a record with everything below it' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    assert_equal [ 'vue_scaffold', 1, 'Project', 1 ], document.values_at('format', 'version', 'model', 'count')
    assert_not document.key?('encrypted')                                    # (always: not said)
    record = document['records'].first
    assert_equal [ project.id, 'Apollo' ], record.values_at('id', 'name')
    assert_not record.key?('lock_version')
    assert_equal [ 'Launch' ], record['_children_']['tasks'].map { |t| t['name'] }
    assert_equal [ 'urgent' ], record['_children_']['tasks'].first['labels'] # arrays as they are
    assert_not record['_children_'].key?('audits')       # the trail stays with its database
    assert_not record['_children_'].key?('permissions')  # so do the grants
  end

  test 'export: marked rows, and the whole list' do
    sign_in(data.admin)
    marks = [ project, data[:other_project] ].map { |p| { id: p.id, label: p.name }.to_json }
    assert_equal 2, export('/en/projects/0/serialize', { '_batch_' => marks })['count']
    assert_equal Project.count, export('/en/projects/serialize_all')['count']
  end

  test 'export needs the serialize permission, and covers only what it was granted on' do
    sign_in(data.member)
    get '/en/projects/serialize_all'
    assert_response :forbidden
    grant('serialize')
    document = export('/en/projects/serialize_all')
    assert_equal [ project.id ], document['records'].map { |r| r['id'] }  # not the other project
    assert document['records'].first['_children_']['tasks'].any?          # descendants: its tasks too
  end

  test 'export and import are files: the socket answers 405' do
    sign_in(data.admin)
    assert_equal 405, scaffold(:get, '/en/projects/serialize_all').status
  end

  test 'import restores what is missing and keeps the rest' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    removed = data[:task]
    VueScaffold::Audit.disable { Task.where(id: removed.id).delete_all }
    body = import('/en/projects/deserialize', document)
    assert_equal 'is-success', body['_message_']['css_class'], body['_message_']['text']
    restored = Task.find(removed.id) # same id
    assert_equal [ removed.name, [ 'urgent' ] ], [ restored.name, restored.labels ]
    assert_match(/1 added/, body['_message_']['text'])
  end

  test 'import (overwrite) puts exported values back' do
    sign_in(data.admin)
    project.update_columns(budget: 100)
    document = export("/en/projects/#{project.id}/serialize")
    project.update_columns(budget: 999)
    import('/en/projects/deserialize', document)
    assert_equal 999, project.reload.budget # kept
    import('/en/projects/deserialize_overwrite', document)
    assert_equal 100, project.reload.budget
  end

  test 'import is all or nothing: one bad record and the database is unchanged' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    record = document['records'].first
    record.merge!('id' => SecureRandom.uuid, 'name' => 'Brand new')
    record['_children_']['tasks'].each { |t| t['id'] = SecureRandom.uuid }
    record['_children_'].delete('notes')
    # a reference to a record that exists nowhere
    record['_children_']['tasks'].first['project_id'] = { '_ref_' => 'Project', 'id' => SecureRandom.uuid, 'key' => { 'name' => 'Nowhere' } }
    count = Task.count
    body = import('/en/projects/deserialize', document)
    assert_equal 'is-danger', body['_message_']['css_class']
    assert_nil Project.find_by(name: 'Brand new')
    assert_equal count, Task.count
  end

  test 'a reference is found by its unique key when the id differs' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    task = document['records'].first['_children_']['tasks'].first
    task.merge!('id' => SecureRandom.uuid, 'name' => 'Restored elsewhere')
    document['records'].first['id'] = SecureRandom.uuid # the project matches by its unique name instead
    document['records'].first['_children_'].delete('notes')
    body = import('/en/projects/deserialize', document)
    assert_equal 'is-success', body['_message_']['css_class'], body['_message_']['text']
    assert_equal project.id, Task.find_by!(name: 'Restored elsewhere').project_id
  end

  test 'import needs the deserialize permission where records land' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    as(data.member)
    import('/en/projects/deserialize', document)
    assert_response :forbidden
  end

  test 'with deserialize granted on a record, a user restores below it, and nowhere else' do
    grant('serialize')
    grant('deserialize')
    sign_in(data.member)
    document = export("/en/projects/#{project.id}/serialize")
    VueScaffold::Audit.disable { Task.where(id: data[:task].id).delete_all }
    assert_equal 'is-success', import('/en/projects/deserialize', document)['_message_']['css_class']
    assert Task.exists?(data[:task].id)
    # children always land under the record they are nested in (whatever their file says)
    document['records'].first['_children_']['tasks'].each { |t| t['project_id'] = { '_ref_' => 'Project', 'id' => data[:other_project].id } }
    import('/en/projects/deserialize_overwrite', document)
    assert_equal project.id, Task.find(data[:task].id).project_id
    # a new project is outside what the member was given: refused, nothing created
    document['records'].first.merge!('id' => SecureRandom.uuid, 'name' => 'Theirs now')
    document['records'].first['_children_']['tasks'].each { |t| t['id'] = SecureRandom.uuid; t['name'] = "copy-#{t['name']}" }
    document['records'].first['_children_'].delete('notes')
    body = import('/en/projects/deserialize', document)
    assert_equal 'is-danger', body['_message_']['css_class']
    assert_match(/not allowed/, body['_message_']['text'])
    assert_nil Project.find_by(name: 'Theirs now')
    assert_empty Task.where('name LIKE ?', 'copy-%')
  end

  test 'an import puts values back as exported, without validating or cleaning them again' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    task = document['records'].first['_children_']['tasks'].first
    task['name'] = '<b>as exported</b>'  # (a file sealed with the key: as good as one the site made)
    task['priority'] = nil
    assert_equal 'is-success', import('/en/projects/deserialize_overwrite', document)['_message_']['css_class']
    assert_equal '<b>as exported</b>', Task.find(task['id']).name
  end

  test 'a model with rules of its own and no query exports only the records they allow' do
    own_rules = Class.new(ActiveRecord::Base) do
      self.table_name = 'tasks'
      def self.name = 'OwnRulesTask'
      def authorized_for?(user, permission = 'read', options = {}) = (name == 'Launch')
    end
    json = VueScaffold::Serialization::Exporter.new(data.member).export(own_rules, own_rules.all)
    assert_equal [ 'Launch' ], unseal(json)['records'].map { |r| r['name'] }
  end

  test 'a file whose columns differ anywhere in its tree asks before importing, says what that does, and is kept on the server for the answer' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    tree = document['records'].first['_children_']
    tree['tasks'].each { |t| t.delete('priority'); t['name'] = "#{t['name']} (from the file)"; t['legacy_code'] = 'L1' } # a branch: priority made since, legacy_code dropped
    tree['notes'].each { |n| n['mood'] = 'happy' }                                    # a leaf: a column dropped since
    upload = -> { import('/en/projects/deserialize_overwrite', document)['_confirm_'] }
    answer = ->(params) { post('/en/projects/deserialize_overwrite', params: params); import_answer }
    ask = upload.call
    assert ask                                                                       # asked first: nothing imported yet
    text = CGI.unescapeHTML(ask['text'])
    assert_includes text, '<li>Tasks<ul><li><b>priority</b> — New since the export'
    assert_includes text, '<li><b>legacy_code</b> — In the file but no longer in the database'
    assert_includes text, '<li>Comments<ul><li><b>mood</b> — In the file but no longer in the database' # the leaf too
    assert_equal 'Launch', data[:task].reload.name
    kept = Dir.glob(VueScaffold::Attachments.cache_dir.join('imports', "#{ask['upload']}.{dump,meta}"))
    assert_equal 2, kept.size                                                        # the file (as uploaded: encrypted) and who it is for
    # someone else can't use it
    grant('deserialize')                                                            # a member who may import here, all the same
    as(data.member)
    assert answer.(_upload_: ask['upload'])['_reupload_']                            # not theirs: as if gone
    assert_equal 2, Dir.glob(VueScaffold::Attachments.cache_dir.join('imports', "#{ask['upload']}.{dump,meta}")).size
    as(data.admin)
    body = answer.(_upload_: ask['upload'])                                         # continue: no file sent again
    assert_equal 'is-success', body.dig('_message_', 'css_class')
    assert_match(/from the file/, data[:task].reload.name)
    assert_empty Dir.glob(VueScaffold::Attachments.cache_dir.join('imports', "#{ask['upload']}.{dump,meta}")) # gone once imported
    assert answer.(_upload_: ask['upload'])['_reupload_']                            # (once only)
    # cancel: the file goes, nothing imported
    ask = upload.call
    answer.(_upload_: ask['upload'], _cancel_: '1')
    assert_empty Dir.glob(VueScaffold::Attachments.cache_dir.join('imports', "#{ask['upload']}.{dump,meta}"))
    # unanswered for an hour: gone too (the client then sends the file again)
    ask = upload.call
    Dir.glob(VueScaffold::Attachments.cache_dir.join('imports', "#{ask['upload']}.*")).each { |f| File.utime(Time.now - 7200, Time.now - 7200, f) }
    assert answer.(_upload_: ask['upload'])['_reupload_']
    assert_equal 'is-success', import('/en/projects/deserialize_overwrite', document, _confirmed_: '1').dig('_message_', 'css_class')
  end

  test "a required column made since the export is named: recreated records would fail" do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    document['records'].first['_children_']['tasks'].each { |t| t.delete('name') } # (tasks.name: NOT NULL, no default)
    assert_includes CGI.unescapeHTML(import('/en/projects/deserialize', document).dig('_confirm_', 'text')), '<b>name</b> — New and required with no default'
  end

  test 'a tree bigger than a chunk streams out in chunks and comes back whole, its progress sent to the socket' do
    rows = (1..2500).map { |i| { id: SecureRandom.uuid, project_id: project.id, name: "Bulk #{i}", priority: i % 5, created_at: Time.now, updated_at: Time.now } }
    VueScaffold::Replication::WriteCheck.unchecked { Task.insert_all(rows) } # (a fixture)
    sign_in(data.admin)
    file = export_file("/en/projects/#{project.id}/serialize")
    lines = file.lines
    assert_equal 1 + 1 + 3 + 1, lines.size                                   # header, schema, 2,501 tasks + the project + its note in 3 chunks, end
    assert file.bytesize < 2500 * 60                                          # deflated (the tasks' JSON alone: ~250 bytes each)
    VueScaffold::Audit.disable { Task.where(project_id: project.id).delete_all }
    body = import('/en/projects/deserialize', file)
    assert_equal 'is-success', body.dig('_message_', 'css_class')
    assert_equal 2501, Task.where(project_id: project.id).count
    signals = ActionCable.server.pubsub.instance_variable_get(:@channels_data).to_h.values.flatten.map { |m| JSON.parse(m) rescue {} }
    assert signals.any? { |m| m['type'] == 'import' && m['state'] == 'running' && m['percent'].is_a?(Integer) } # progress, as it read the file
  end

  test 'a dump with one bad chunk is refused whole: nothing is imported, not even the chunks before it' do
    VueScaffold::Replication::WriteCheck.unchecked { Task.insert_all((1..2500).map { |i| { id: SecureRandom.uuid, project_id: project.id, name: "Bulk #{i}", created_at: Time.now, updated_at: Time.now } }) } # (a fixture)
    sign_in(data.admin)
    lines = export_file("/en/projects/#{project.id}/serialize").lines # header, schema, 3 record chunks, end
    VueScaffold::Audit.disable { Task.where(project_id: project.id).delete_all }
    edited = lines.dup.tap { |l| l[4] = l[4].sub(/.{8}$/) { |tail| tail.reverse } }         # the third record chunk changed
    moved = lines.dup.tap { |l| l[3], l[4] = l[4], l[3] }                                   # two chunks swapped
    foreign = lines.dup.tap { |l| l[4] = export_file("/en/projects/#{data[:other_project].id}/serialize").lines[2] } # one from another file
    cut = lines[0..-2]                                                                      # no end
    schema_moved = lines.dup.tap { |l| l[1], l[2] = l[2], l[1] }                            # even the first two (not a key problem)
    schema_far = lines.dup.tap { |l| l[1], l[4] = l[4], l[1] }                              # the first moved further down
    schema_edited = lines.dup.tap { |l| l[1] = l[1].sub(/.{8}$/) { |tail| tail.reverse } }  # the first changed
    { edited: edited, moved: moved, foreign: foreign, schema_moved: schema_moved, schema_far: schema_far, schema_edited: schema_edited, cut: cut }.each do |name, file|
      body = import('/en/projects/deserialize', file.join)
      assert_equal 'is-danger', body.dig('_message_', 'css_class'), name
      assert_match(name == :cut ? /incomplete/ : /changed or damaged since it was exported/, body.dig('_message_', 'text'), name) # said plainly
      assert_equal 0, Task.where(project_id: project.id).count, name                       # the chunks before it: rolled back too
    end
    assert_equal 'is-success', import('/en/projects/deserialize', lines.join).dig('_message_', 'css_class') # the dump as exported: whole
    assert_equal 2501, Task.where(project_id: project.id).count
  end

  test "plain import checks an existing root before skipping it: no tree lands under a record the user may not deserialize" do
    grant('deserialize')                                                    # on Apollo (the member's), not Gemini
    sign_in(data.admin)
    document = export("/en/projects/#{data[:other_project].id}/serialize") # Gemini, with its task Orbit
    VueScaffold::Audit.disable { Task.where(id: data[:other_task].id).delete_all }
    as(data.member)
    body = import('/en/projects/deserialize', document)                    # overwrite off: Gemini exists (same id)
    assert_match(/not allowed/, body.dig('_message_', 'text'))
    assert_not Task.exists?(data[:other_task].id)                           # (before: skipped unchecked, Orbit created under Gemini)
    document['records'].first['id'] = SecureRandom.uuid                     # only the name matches (unique): the same
    assert_match(/not allowed/, import('/en/projects/deserialize', document).dig('_message_', 'text'))
    assert_not Task.exists?(data[:other_task].id)
  end

  # an upload queued for its job, the job not run yet
  def queue_import(document)
    upload = Tempfile.new([ 'export', '.vsdump' ]); upload.write(seal(document)); upload.close
    post '/en/projects/deserialize_overwrite', params: { files: [ Rack::Test::UploadedFile.new(upload.path, 'application/octet-stream') ] }
    JSON.parse(response.body).dig('_import_', 'id')
  end

  def run_import(token)
    perform_enqueued_jobs(only: VueScaffold::ImportJob)
    signals = ActionCable.server.pubsub.instance_variable_get(:@channels_data).to_h.values.flatten.map { |m| JSON.parse(m) rescue {} }
    signals.reverse.find { |m| m['type'] == 'import' && m['id'] == token && m['state'] == 'done' }&.dig('message')
  end

  def kept?(token) = File.exist?(VueScaffold::Serialization::Pending.path(token))

  test "the request authorizes queuing an import; the job authorizes the import at each run's start (reruns included)" do
    grant('serialize')
    grant('deserialize')
    sign_in(data.member)
    document = export("/en/projects/#{project.id}/serialize")
    document['records'].first['_children_']['tasks'].first['name'] = 'From the file'
    # the permission gone once it was queued: the job refuses, nothing imported, the file goes
    token = queue_import(document)
    data[:group].permissions.where(name: 'deserialize').destroy_all
    bump(data.member)
    assert_match(/no longer import here/, run_import(token)['text'])
    assert_not_equal 'From the file', data[:task].reload.name
    assert_not kept?(token)
    # still allowed when it runs: imported (a rerun: the same check again)
    grant('deserialize')
    token = queue_import(document)
    assert_equal 'is-success', run_import(token)['css_class']
    assert_equal 'From the file', data[:task].reload.name
    assert_not kept?(token)
  end

  test "a simulation is checked again when the job runs" do
    boss = user('boss', admin: true)
    grant('deserialize')
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    as(boss)
    assert_equal 200, scaffold(:get, "/en/users/#{data.member.id}/simulate").status
    token = queue_import(document)
    VueScaffold::User.where(id: boss.id).update_all(admin: false)              # an admin no more, once it was queued
    assert_match(/no longer import here/, run_import(token)['text'])
  end

  test 'a queued upload outlives the hour an unanswered one gets, and stays when its job fails' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    token = queue_import(document)
    Dir.glob(VueScaffold::Serialization::Pending.dir.join("#{token}.*")).each { |f| File.utime(Time.now - 7200, Time.now - 7200, f) }
    VueScaffold::Serialization::Pending.sweep
    assert kept?(token)                                                         # queued: kept two hours on (a long queue)
    VueScaffold::Serialization::Importer.class_eval { alias_method :queue_test_import, :import; def import(*) = raise(IOError, 'a disk hiccup') }
    assert_raises(IOError) { perform_enqueued_jobs(only: VueScaffold::ImportJob) }
    assert kept?(token)                                                         # failed: kept for a rerun
  ensure
    VueScaffold::Serialization::Importer.class_eval { alias_method :import, :queue_test_import; remove_method :queue_test_import } if VueScaffold::Serialization::Importer.method_defined?(:queue_test_import)
  end

  test "an import's progress and result are kept for the user's browsers, until its result is seen" do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    token = queue_import(document)
    pending = VueScaffold::Serialization::Pending
    assert_equal [ 'queued' ], pending.statuses(data.admin).map { |s| s['state'] } # a reload before the job runs: shown
    run_import(token)
    done = pending.statuses(data.admin).first
    assert_equal [ token, 'done', true, 'is-success' ], [ done['id'], done['state'], done['ok'], done.dig('message', 'css_class') ]
    assert pending.seen!(token, data.admin)
    assert_empty pending.statuses(data.admin)
  end

  test "a file can't make an import hold more than an export's lines: no oversized line, no gzip" do
    sign_in(data.admin)
    huge = ('{"format":"vue_scaffold"' + (' ' * (6 * 1024 * 1024))) # a 6 MB "header" with no end
    assert_match(/Not an export file/, import('/en/projects/deserialize', huge)['_message_']['text'])
    file = export_file("/en/projects/#{project.id}/serialize")
    assert_match(/Not an export file/, import('/en/projects/deserialize', ActiveSupport::Gzip.compress(file))['_message_']['text']) # (chunks are compressed already)
    bad_schema = file.lines.first + ('A' * (6 * 1024 * 1024)) + "\n"   # a schema chunk past 5 MB
    assert_match(/Not an export file/, import('/en/projects/deserialize', bad_schema)['_message_']['text'])
    error = assert_raises(VueScaffold::Serialization::Error) { Project.serialization_schema_changes('config/master.key', user: data.admin) }
    assert_match(/Not an export file/, error.message)                         # a string is content, never a path opened
  end

  test 'chunks close at about 8 MB as well as at 1,000 records, and come back whole' do
    long = 'x' * 200_000
    VueScaffold::Replication::WriteCheck.unchecked { Task.insert_all((1..60).map { |i| { id: SecureRandom.uuid, project_id: project.id, name: "Long #{i} #{long}", created_at: Time.now, updated_at: Time.now } }) } # (a fixture)
    sign_in(data.admin)
    lines = export_file("/en/projects/#{project.id}/serialize").lines
    assert_operator lines.size - 3, :>=, 2                                     # 12 MB of tasks: two record chunks, not one
    VueScaffold::Audit.disable { Task.where(project_id: project.id).delete_all }
    assert_equal 'is-success', import('/en/projects/deserialize', lines.join).dig('_message_', 'css_class')
    assert_equal 61, Task.where(project_id: project.id).count
  end

  test 'one chunk limit for export and import: a record past it is refused at export, by name; a line past it at import' do
    setting = VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_chunk_limit')
    big = Gadget.create!(name: 'Huge', photo: Base64.strict_encode64(SecureRandom.random_bytes(1_500_000))) # ~2 MB of file that won't compress
    sign_in(data.admin)
    file = Gadget.serialization_export(user: data.admin, scope: Gadget.where(id: big.id)) # under the default (128 MB): exported
    setting.update!(value: '1')                                                 # 1 MB (a setting: changed at run time)
    VueScaffold.config.cache.clear
    Rails.cache.delete('configurations/serialization_chunk_limit')
    error = assert_raises(VueScaffold::Serialization::Error) { Gadget.serialization_export(user: data.admin, scope: Gadget.where(id: big.id)) }
    assert_match(/'Huge' is too large to export \(\d+ MB; the limit is 1 MB/, error.message)
    stream = VueScaffold::ScaffoldChannel.broadcasting_for(data.admin)
    assert_raises(VueScaffold::Serialization::Error) { get "/en/gadgets/#{big.id}/serialize" } # streamed: cut short, the reason to the user's browsers
    notice = broadcasts(stream).map { |m| JSON.parse(m) }.find { |m| m['type'] == 'notice' }
    assert_includes CGI.unescapeHTML(notice.dig('message', 'text')), "Gadget 'Huge' is too large to export"
    result = Gadget.serialization_import(file, user: data.admin, overwrite: true)  # read back under 1 MB: refused the same
    assert_match(/Not an export file/, result.errors.first)
  end

  test 'imports run on their own adapter (a thread: :async) unless the app wants its own queue' do
    previous = VueScaffold.config.import_queue_adapter
    VueScaffold.config.import_queue_adapter = :async
    assert_kind_of ActiveJob::QueueAdapters::AsyncAdapter, VueScaffold::ImportJob.queue_adapter
    assert_kind_of ActiveJob::QueueAdapters::TestAdapter, VueScaffold::TranslationsJob.queue_adapter # (the gem's other jobs, and the app's: the app's adapter)
    VueScaffold.config.import_queue_adapter = nil
    assert_kind_of ActiveJob::QueueAdapters::TestAdapter, VueScaffold::ImportJob.queue_adapter
  ensure
    VueScaffold.config.import_queue_adapter = previous
  end

  test 'encrypted exports: unreadable records, restored with the same key, refused with another' do
    VueScaffold::Configuration.unscoped.find_or_create_by!(name: 'serialization_encryption_key').update!(value: 'backup secret for this site, 32+ chars')
    VueScaffold.config.cache.clear
    sign_in(data.admin)
    file = export_file("/en/projects/#{project.id}/serialize")
    assert JSON.parse(file.lines.first)['check']                              # a readable header, then encrypted chunks
    assert_not_includes file, project.name
    VueScaffold::Audit.disable { Task.where(id: data[:task].id).delete_all }
    assert_equal 'is-success', import('/en/projects/deserialize', file)['_message_']['css_class']
    VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key').update!(value: 'another secret, also 32+ characters')
    VueScaffold.config.cache.clear
    assert_match(/decrypt/, import('/en/projects/deserialize', file)['_message_']['text'])
  end

  test 'notes and their replies travel with the record' do
    reply = VueScaffold::Comment.create!(user: data.admin, commentable: data[:comment], text: 'a reply')
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    note = document['records'].first['_children_']['notes'].first
    assert_equal data[:comment].text, note['text']
    assert_equal [ 'a reply' ], note['_children_']['notes'].map { |n| n['text'] }
    assert_equal({ '_ref_' => 'VueScaffold::User', 'id' => data.admin.id }, note['user_id'].slice('_ref_', 'id'))
    VueScaffold::Audit.disable { VueScaffold::Comment.where(id: reply.id).delete_all }
    assert_equal 'is-success', import('/en/projects/deserialize', document)['_message_']['css_class']
    restored = VueScaffold::Comment.find(reply.id)
    assert_equal [ data[:comment], data.admin ], [ restored.commentable, restored.user ]
  end

  def set_key(value)
    VueScaffold::Configuration.unscoped.where(name: 'serialization_encryption_key').update_all(value: value)
    VueScaffold.config.cache.clear
    Rails.cache.delete('configurations/serialization_encryption_key')
  end

  test 'no export or import without a key of at least 32 characters' do
    sign_in(data.admin)
    file = seal(export("/en/projects/#{project.id}/serialize")) # (sealed with the key it had)
    [ '', ' ' * 40, 'x' * 31 ].each do |key|
      set_key(key)
      get "/en/projects/#{project.id}/serialize"
      assert_response :unprocessable_entity, key.inspect                      # no file
      assert_nil response.headers['Content-Disposition']
      assert_match(/at least 32 characters/, JSON.parse(response.body)['_message_']['text'])
      assert_match(/at least 32 characters/, import('/en/projects/deserialize', file)['_message_']['text'])
      assert_equal key, VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key').value # (none made at export)
    end
    setting = VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key')
    assert_not setting.update(value: 'x' * 31)                                # nor saved short
    assert_not setting.update(value: '')
    assert setting.update(value: 'x' * 32)
    VueScaffold.config.cache.clear
    Rails.cache.delete('configurations/serialization_encryption_key')
    get "/en/projects/#{project.id}/serialize"
    assert_response :ok
  end

  test 'every export is encrypted, with a key made at startup; a file written by hand is refused' do
    set_key('')
    VueScaffold::Models::Configuration.seed!(force: true)
    sign_in(data.admin)
    file = export_file("/en/projects/#{project.id}/serialize")
    key = VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key').value
    assert_match(/\A\h{64}\z/, key)                                           # SecureRandom.hex(32)
    assert JSON.parse(file.lines.first)['check']
    assert_not_includes file, project.name
    assert_empty VueScaffold::Audit.unscoped.where(item_type: 'VueScaffold::Configuration').where("data::text LIKE ?", "%#{key}%") # never in the trail
    # a plain file (a forged note's author, say) is refused, nothing imported
    plain = unseal(file)
    plain['records'].first['_children_']['notes'].first['user_id'] = { '_ref_' => 'VueScaffold::User', 'id' => data.member.id }
    header = JSON.parse(file.lines.first).except('file', 'salt', 'check')         # (written by hand: records in plain JSON)
    body = import('/en/projects/deserialize_overwrite', ([ header.to_json ] + plain['records'].map(&:to_json)).join("\n") + "\n")
    assert_match(/Not an export file/, body['_message_']['text'])
    assert_equal data.admin, data[:comment].reload.user
    # nor one whose chunks were changed, moved, or cut short
    lines = file.lines
    changed = lines.dup.tap { |l| l[2] = l[2].sub(/.{8}$/) { |tail| tail.reverse } } # (a chunk's bytes)
    moved = lines.dup.tap { |l| l[1], l[2] = l[2], l[1] }
    [ changed, moved ].each { |l| assert_match(/changed or damaged/, import('/en/projects/deserialize', l.join)['_message_']['text']) }
    assert_match(/cut short/, import('/en/projects/deserialize_overwrite', lines[0..-2].join)['_message_']['text'])
  end

  test "the gem's settings show to site admins only, also to users who may read, edit and export Configurations" do
    %w[read update serialize].each { |name| data[:group].permissions.create!(name: name, item_type: 'VueScaffold::Configuration', permissible_self: true, permissible_descendants: true) }
    bump(data.member)
    VueScaffold::Configuration['app_greeting', 'Hello'] # an app's own setting: by the permissions
    key = VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key')
    title = VueScaffold::Configuration.unscoped.find_by!(name: 'site_title')
    own = VueScaffold::Configuration.unscoped.find_by!(name: 'app_greeting')
    sign_in(data.admin)
    assert_equal 200, scaffold(:put, "/en/configurations/#{key.id}", { value: 'changed by an admin, long enough for a key', lock_version: key.reload.lock_version }).status # (an audit entry)
    as(data.member)
    names = items(scaffold(:get, '/en/configurations', { _pagination_: { page: 1, size: 100 }.to_json })).map { |i| i.dig('name', 'value') }
    assert_equal [ 'app_greeting' ], names & (VueScaffold::Models::Configuration::SETTINGS.keys + [ 'app_greeting' ])
    [ key, title ].each do |setting|
      assert_includes [ 403, 404 ], scaffold(:get, "/en/configurations/#{setting.id}").status
      assert_includes [ 403, 404 ], scaffold(:put, "/en/configurations/#{setting.id}", { value: 'hacked', lock_version: setting.reload.lock_version }).status
    end
    assert_not_equal 'hacked', title.reload.value
    assert_empty VueScaffold::Audit.authorized_query(data.member).where(item_type: 'VueScaffold::Configuration', item_id: key.id)
    assert_equal 200, scaffold(:put, "/en/configurations/#{own.id}", { value: 'Hi', lock_version: own.reload.lock_version }).status
    assert_includes [ 403, 404, 406 ], scaffold(:put, "/en/configurations/#{own.id}", { name: 'site_title', lock_version: own.reload.lock_version }).status # not renamed into one (names are unique)
    assert_equal 'app_greeting', own.reload.name
    get '/en/configurations/serialize_all'
    assert_response :ok
    assert_equal [ 'app_greeting' ], unseal(response.body)['records'].map { |r| r['name'] }
    as(data.admin)
    assert_equal 200, scaffold(:get, "/en/configurations/#{key.id}").status
  end

  test 'at startup a key is made when none is set' do
    VueScaffold::Configuration.unscoped.where(name: 'serialization_encryption_key').update_all(value: '')
    Rails.cache.delete('configurations/serialization_encryption_key')
    VueScaffold::Models::Configuration.seed!(force: true)
    assert_match(/\A\h{64}\z/, VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key').value)
    VueScaffold::Models::Configuration.seed!(force: true)                      # kept: made once
    assert_equal 1, VueScaffold::Configuration.unscoped.where(name: 'serialization_encryption_key').count
  end

  test "a nested export lists only the screen's model, under a parent the user reads" do
    data[:group].permissions.create!(name: 'serialize', item_type: 'Project', permissible_self: true, permissible_descendants: true) # every project
    bump(data.member)
    sign_in(data.member)
    get '/en/projects/serialize_all', params: { _nesting_: { parent: 'VueScaffold::Group', parent_id: data[:group].id, association: 'users' }.to_json }
    assert_equal 400, response.status                                          # users, not projects
    get '/en/tasks/serialize_all', params: { _nesting_: { parent: 'Project', parent_id: data[:other_project].id, association: 'tasks' }.to_json }
    assert_includes [ 401, 403, 404 ], response.status                         # a project they don't read
  end

  test "non-permissible models (users, ...) are exported by site admins only; a record's notes go with it" do
    data[:group].permissions.create!(name: 'serialize', item_type: 'VueScaffold::User', permissible_self: true, permissible_descendants: true) # (granted all the same)
    grant('serialize')
    sign_in(data.member)
    get '/en/users/serialize_all'
    assert_includes [ 401, 403 ], response.status
    record = export("/en/projects/#{project.id}/serialize")['records'].first
    assert record['_children_'].key?('tasks')                                  # the tree below it, without checks on each child
    assert record['_children_'].key?('notes')                                  # notes too (just notes)
    reset!; sign_in(data.admin)
    get '/en/users/serialize_all'
    assert_response :ok
  end

  test 'read, serialize and deserialize on the model alone export and restore the whole tree' do
    archivists = VueScaffold::Group.create!(name: 'Archivists', enabled: true) # (nothing but these three)
    %w[read serialize deserialize].each { |name| archivists.permissions.create!(name: name, item_type: 'Project', permissible_self: true, permissible_descendants: false) }
    archivist = user('archivist')
    VueScaffold::Membership.create!(user: archivist, group: archivists, enabled: true)
    sign_in(archivist)
    document = export("/en/projects/#{project.id}/serialize")
    tree = document['records'].first['_children_']
    assert tree['tasks'].any? && tree['notes'].any?
    VueScaffold::Audit.disable do
      VueScaffold::Comment.where(commentable: project).delete_all
      Task.where(project_id: project.id).delete_all
      Project.where(id: project.id).delete_all
    end
    assert_equal 'is-success', import('/en/projects/deserialize', document)['_message_']['css_class']
    assert Project.exists?(project.id)
    assert_equal tree['tasks'].map { |t| t['id'] }.sort, Task.where(project_id: project.id).pluck(:id).sort # (no grant on tasks: the tree)
    assert_equal tree['notes'].map { |n| n['id'] }, VueScaffold::Comment.where(commentable: project).pluck(:id) # and its notes
    # deserialize restores the tree as exported; it gives no right to change it
    task = Task.where(project_id: project.id).first
    assert_includes [ 401, 403 ], scaffold(:post, '/en/projects', { name: 'Mine' }).status
    assert_includes [ 401, 403 ], scaffold(:put, "/en/projects/#{project.id}", { name: 'Renamed', lock_version: project.reload.lock_version }).status
    assert_includes [ 401, 403, 404 ], scaffold(:put, "/en/tasks/#{task.id}", { name: 'Renamed', lock_version: task.lock_version }).status
    assert_includes [ 401, 403 ], scaffold(:post, '/en/tasks', { name: 'Mine', project_id: project.id }).status
    assert_not Project.exists?(name: 'Mine')
    assert_equal project.name, project.reload.name
    # the grant is checked on the file's records: without deserialize, refused
    archivists.permissions.where(name: 'deserialize').destroy_all
    as(archivist)
    import('/en/projects/deserialize_overwrite', document)
    assert_response :forbidden
  end

  test "the gem's permissible models (translations, ...) export with the serialize permission" do
    data[:group].permissions.create!(name: 'read', item_type: 'VueScaffold::Translation', permissible_self: true, permissible_descendants: true)
    data[:group].permissions.create!(name: 'serialize', item_type: 'VueScaffold::Translation', permissible_self: true, permissible_descendants: true)
    bump(data.member)
    sign_in(data.member)
    get '/en/translations/serialize_all'
    assert_response :ok
    assert unseal(response.body)['records'].any?
  end

  test 'a file for another model, or not an export, is refused' do
    sign_in(data.admin)
    assert_match(/another kind/, import('/en/projects/deserialize', { format: 'vue_scaffold', version: 1, model: 'Task', records: [] })['_message_']['text'])
    assert_match(/Not an export/, import('/en/projects/deserialize', 'hello')['_message_']['text'])
  end

  test "audits, sessions and grants never travel, whatever the association's name or keys; a group's own grants do" do
    renamed = Class.new(Project) do # (associations a host could declare; anonymous: never listed among the app's models)
      def self.name = 'Project'
      has_many :grants, class_name: 'VueScaffold::Permission', as: :item
      has_many :rules, class_name: 'VueScaffold::Permission', foreign_key: :item_id
      has_many :trail, class_name: 'VueScaffold::Audit', foreign_key: :item_id
      has_many :logins, class_name: 'VueScaffold::Session', foreign_key: :id
    end
    names = VueScaffold::Serialization.child_associations(renamed).map { |a| a.name.to_s }
    assert_empty names & %w[grants rules trail logins permissions audits]
    assert_includes names, 'tasks'
    assert_includes VueScaffold::Serialization.child_associations(VueScaffold::Group).map { |a| a.name.to_s }, 'permissions'
  end


  test "an app's record never takes the platform's records along; a file holding them is refused, by site admins too" do
    host = Class.new(Project) do # (an app's model linked to users by an existing column: no migration needed)
      def self.name = 'Project'
      has_one :account, class_name: 'VueScaffold::User', primary_key: :name, foreign_key: :login
      has_many :members, class_name: 'VueScaffold::Membership', foreign_key: :user_id
    end
    names = VueScaffold::Serialization.child_associations(host).map { |a| a.name.to_s }
    assert_empty names & %w[account members]
    assert_includes names, 'notes'                                             # (notes still go)
    assert_includes VueScaffold::Serialization.child_associations(VueScaffold::User).map { |a| a.name.to_s }, 'memberships' # the platform's own trees: from their screens
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    grant = { '_model' => 'VueScaffold::Permission', 'id' => SecureRandom.uuid, 'group_id' => data[:group].id, 'name' => 'delete',
              'item_type' => 'Project', 'item_id' => project.id, 'permissible_self' => true, 'permissible_descendants' => true, 'enabled' => true }
    document['records'].first['_children_'] = (document['records'].first['_children_'] || {}).merge('permissions' => [ grant ])
    answer = import('/en/projects/deserialize_overwrite', document, { _confirmed_: '1' }) # (past the schema question)
    assert_match(/Permission delete: permissions can&#39;t be imported with this record/, answer.dig('_message_', 'text').to_s)
    assert_not VueScaffold::Permission.exists?(grant['id'])
  end

  test "a JSON value shaped like a reference stays a value: nothing is looked up by it" do
    %w[read update serialize deserialize].each { |n| data[:group].permissions.create!(name: n, item_type: 'Gadget', permissible_self: true, permissible_descendants: true) }
    bump(data.member)
    gadget = Gadget.create!(name: 'probe')
    probe = { '_ref_' => 'VueScaffold::User', 'id' => SecureRandom.uuid, 'key' => { 'admin' => true, 'login' => 'nobody' } }
    VueScaffold::Audit.disable { Gadget.where(id: gadget.id).update_all(settings: probe) }
    sign_in(data.member)
    get "/en/gadgets/#{gadget.id}/serialize"
    body = import_file('/en/gadgets/deserialize_overwrite', response.body)
    assert_equal 'is-success', body.dig('_message_', 'css_class')                 # (a miss would refuse, naming the key)
    assert_equal probe, gadget.reload.settings
  end

  test "children of a model without rules (:private) travel with the record for everyone, both ways: the app's to secure" do
    original = VueScaffold.method(:unruled_model?)
    VueScaffold.define_singleton_method(:unruled_model?) { |model| model == Task || original.call(model) } # (tasks, here: no rules)
    project = data[:project]
    %w[serialize deserialize].each { |name| data[:group].permissions.create!(name: name, item: project, permissible_self: true, permissible_descendants: true) }
    bump(data.member)
    sign_in(data.member)
    get "/en/projects/#{project.id}/serialize"
    file = response.body
    assert unseal(file)['records'].first.dig('_children_', 'tasks').any?
    VueScaffold::Audit.disable { VueScaffold::Replication::WriteCheck.unchecked { Task.where(id: data[:task].id).update_all(name: 'changed since') } } # (a fixture)
    assert_equal 'is-success', import_file('/en/projects/deserialize_overwrite', file).dig('_message_', 'css_class')
    assert_equal 'Launch', data[:task].reload.name
  ensure
    VueScaffold.define_singleton_method(:unruled_model?, original)
  end
  test 'a round trip is exact: times to the microsecond; overwriting from an unchanged file writes nothing (no updates, no audits)' do
    project = data[:project]
    project.update_columns(created_at: Time.utc(2019, 9, 10, 11, 21, 29, 58_635), updated_at: Time.utc(2019, 9, 10, 11, 21, 29, 58_635))
    file = VueScaffold::Serialization::Exporter.new(data.admin).export(Project, Project.unscoped.where(id: project.id))
    audits = VueScaffold::Audit.unscoped.count
    result = VueScaffold::Serialization::Importer.new(data.admin, overwrite: true).import(Project, file)
    assert result.ok?, result.errors.inspect
    assert_equal 58_635, project.reload.created_at.usec
    assert_equal audits, VueScaffold::Audit.unscoped.count                      # (nothing changed: nothing written)
  end
end
