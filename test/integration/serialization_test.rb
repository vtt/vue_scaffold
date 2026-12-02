require 'test_helper'

# Export and import (backup and restore, format 2) of Serializable models:
# the built-in actions over HTTP, the "serialize" / "deserialize"
# permissions, and the all-or-nothing restore.
class SerializationTest < ScaffoldTestCase
  def project = data[:project]

  def export(path, params = {})
    get path, params: params
    assert_response :ok
    assert_match(/attachment; filename="projects-.*\.json"/, response.headers['Content-Disposition'])
    JSON.parse(response.body)
  end

  def import(path, document)
    file = Tempfile.new([ 'export', '.json' ])
    file.write(document.is_a?(String) ? document : JSON.generate(document))
    file.close
    post path, params: { files: [ Rack::Test::UploadedFile.new(file.path, 'application/json') ] }
    JSON.parse(response.body) if response.body.present?
  ensure
    file&.unlink
  end

  def grant(name)
    data[:group].permissions.create!(name: name, item: project, permissible_self: true, permissible_descendants: true)
    bump(data.member)
  end

  test 'export: a record with everything below it, as readable JSON' do
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    assert_equal [ 'vue_scaffold', 3, 'Project', 1, false ], document.values_at('format', 'version', 'model', 'count', 'encrypted')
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

  test 'encrypted exports: unreadable records, restored with the same key, refused with another' do
    VueScaffold::Configuration.unscoped.find_or_create_by!(name: 'serialization_encryption_key').update!(value: 'backup secret')
    VueScaffold.config.cache.clear
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    assert document['encrypted']
    assert_kind_of String, document['records']
    assert_not_includes document['records'], project.name
    VueScaffold::Audit.disable { Task.where(id: data[:task].id).delete_all }
    assert_equal 'is-success', import('/en/projects/deserialize', document)['_message_']['css_class']
    VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key').update!(value: 'another secret')
    VueScaffold.config.cache.clear
    assert_match(/decrypt/, import('/en/projects/deserialize', document)['_message_']['text'])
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

  test 'a file for another model, or not an export, is refused' do
    sign_in(data.admin)
    assert_match(/another kind/, import('/en/projects/deserialize', { format: 'vue_scaffold', version: 2, model: 'Task', records: [] })['_message_']['text'])
    assert_match(/Not an export/, import('/en/projects/deserialize', 'hello')['_message_']['text'])
  end

  test 'a version 2 file (plain names for the gem models) still imports' do
    reply = VueScaffold::Comment.create!(user: data.admin, commentable: data[:comment], text: 'a reply')
    sign_in(data.admin)
    document = export("/en/projects/#{project.id}/serialize")
    plain = ->(text) { text.gsub('"VueScaffold::User"', '"User"').gsub('"VueScaffold::Comment"', '"Comment"') }
    legacy = JSON.parse(plain.call(JSON.generate(document.merge('version' => 2))))
    assert_includes JSON.generate(legacy), '"_ref_":"User"'
    VueScaffold::Audit.disable { VueScaffold::Comment.where(id: reply.id).delete_all }
    body = import('/en/projects/deserialize', legacy)
    assert_equal 'is-success', body['_message_']['css_class'], body['_message_']['text']
    restored = VueScaffold::Comment.find(reply.id)
    assert_equal [ data[:comment], data.admin ], [ restored.commentable, restored.user ] # "Comment" and "User" read as the gem's
  end
end
