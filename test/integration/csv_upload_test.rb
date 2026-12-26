require 'test_helper'

# Upload CSV (list: { csv_upload: }; Handler::CsvUpload), its preview:
# off unless the model asks for it; each row run as its form save would be
# (create or update, matched by the key among the rows the person's list
# has), in a transaction rolled back; the file's columns set, left as they
# are, or the whole file refused; links by label among what the person may
# pick. Nothing written.
class CsvUploadTest < ScaffoldTestCase
  HEADER = 'Project,Name,Done,Priority,Due at'.freeze

  def with_tasks_config(extra)
    original = Task.method(:vs_config)
    Task.define_singleton_method(:vs_config) { original.call.deep_merge(extra) }
    VueScaffold::Model.clear_configs
    yield
  ensure
    Task.singleton_class.send(:remove_method, :vs_config)
    Task.define_singleton_method(:vs_config, original)
    VueScaffold::Model.clear_configs
  end

  def uploading(&) = with_tasks_config(list: { csv_upload: { columns: %i[project name done priority due_at], key: %i[project name] } }, &)

  # the preview of a file (its text), or the answer as it is
  def upload(text, params = {}, headers: {})
    file = Tempfile.new([ 'tasks', '.csv' ])
    file.binmode
    file.write(text)
    file.close
    post '/en/tasks/upload_csv', params: params.merge(files: [ Rack::Test::UploadedFile.new(file.path, 'text/csv') ]), headers: headers
    body = response.body.present? ? (JSON.parse(response.body) rescue {}) : {}
    body['_csv_upload_'] || body
  ensure
    file&.unlink
  end

  def row(preview, line) = preview['rows'].find { |r| r['line'] == line }

  # the upload applied, as the screen sends it after its preview
  def apply(preview, extra = {})
    versions = preview['rows'].to_h { |r| [ r['line'].to_s, r['id'] ? [ r['id'], r['lock_version'] ] : nil ] }
    post '/en/tasks/upload_csv', params: { '_upload_' => preview['upload'], '_hash_' => preview['hash'], '_versions_' => versions.to_json, '_apply_' => '1' }.merge(extra)
    JSON.parse(response.body)
  end

  test 'off unless the model asks for it: no action, no menu entry' do
    sign_in(data.admin)
    assert_not Task.vs_normalized_config['actions'].key?('upload_csv')
    post '/en/tasks/upload_csv'
    assert_response :not_found
  end

  test 'never for the platform models, whatever their config' do
    with_tasks_config({}) do
      assert_not VueScaffold::Group.vs_normalized_config['actions'].key?('upload_csv')
    end
  end

  test 'the preview: new, changed (old and new), unchanged; nothing written' do
    uploading do
      sign_in(data.admin)
      config = scaffold(:get, '/en/tasks').body.dig('_scaffold_', 'config')
      assert_equal({ 'type' => 'collection', 'upload' => true, 'label' => 'Upload CSV' }, config['actions']['upload_csv'].slice('type', 'upload', 'label'))
      assert_not config['actions']['upload_csv'].key?('permission') # (its writes judged as create and update, never by a permission of its own)
      launch = data[:task]
      before = [ Task.count, VueScaffold::Audit.count, launch.reload.lock_version ]
      preview = upload(<<~CSV)
        #{HEADER},Labels
        Apollo,Launch,false,3,,urgent
        Apollo,Landing,yes,2,2027-01-04 09:30:00,
        Gemini,Orbit,false,,,
      CSV
      assert_equal 'UTF-8', preview['encoding']
      assert_equal [ 'Project', 'Name', 'Done', 'Priority', 'Due at' ], preview['set']
      assert_equal [ 'Labels' ], preview['kept'] # (a column of the list, not csv_upload's)
      assert_equal({ 'new' => 1, 'changed' => 1, 'unchanged' => 1, 'error' => 0 }, preview['counts'])
      assert_equal [ 'changed', 'Launch', [ [ 'Priority', '1', '3' ] ] ], row(preview, 2).values_at('kind', 'label', 'changes')
      assert_equal 'new', row(preview, 3)['kind']
      assert_includes row(preview, 3)['changes'], [ 'Due at', nil, '2027-01-04 09:30:00' ]
      assert_equal 'unchanged', row(preview, 4)['kind']
      assert_equal before, [ Task.count, VueScaffold::Audit.count, launch.reload.lock_version ]
      assert_equal 1, launch.priority
      assert_match(/\A\h{64}\z/, preview['hash'])
      assert_match(/\A\h{32}\z/, preview['upload'])
    end
  end

  test "a member: their project's rows; a link to a project they can't read is no project they can choose, never \"exists\"" do
    uploading do
      sign_in(data.member)
      preview = upload(<<~CSV)
        #{HEADER}
        Apollo,Launch,true,1,
        Apollo,Docking,false,,
        Gemini,Orbit,true,,
        Gemini,Spacewalk,false,,
      CSV
      assert_equal 'changed', row(preview, 2)['kind']
      assert_equal 'new', row(preview, 3)['kind']
      [ 4, 5 ].each do |line|
        assert_equal 'error', row(preview, line)['kind']
        assert_equal [ 'Project: No “Gemini” you can choose.' ], row(preview, line)['errors']
      end
      assert_not data[:other_task].reload.done
    end
  end

  test "a row whose key is blank is an error naming the key, never a create without it" do
    uploading do
      sign_in(data.member)
      preview = upload("#{HEADER}\n,Loose end,false,,\n")
      assert_equal [ 'error', [ 'Project: can\'t be blank' ] ], row(preview, 2).values_at('kind', 'errors')
      assert_equal 0, Task.where(name: 'Loose end').count
    end
  end

  test 'whoever can neither create nor update the list is refused the upload, before any row' do
    uploading do
      reader = user('reader')
      group = VueScaffold::Group.create!(name: 'Readers', parent: data[:top], enabled: true)
      group.permissions.create!(name: 'read', item: data[:project], permissible_self: true, permissible_descendants: true, enabled: true)
      VueScaffold::Membership.create!(user: reader, group: group, enabled: true)
      sign_in(reader.reload)
      upload("#{HEADER}\nApollo,Launch,true,1,\n")
      assert_includes [ 401, 403 ], response.status
      assert_not data[:task].reload.done
    end
  end

  test 'a header that is no column of the list refuses the whole file, with a security entry; nothing read further' do
    uploading do
      sign_in(data.admin)
      answer = upload("Name,Api key,Secret stuff\nLaunch,x,y\n")
      assert_response :unprocessable_entity
      assert_includes answer.dig('_message_', 'text'), 'Api key, Secret stuff'
      audit = VueScaffold::Audit.where(item_type: 'Task', message: 'csv_upload_refused').sole
      assert_equal 'security', audit.event
      assert_equal 'tasks.csv', audit.meta['file'].sub(/tasks.*\.csv/, 'tasks.csv')
    end
  end

  test 'the key columns must be in the file; one key twice in the file is an error on both rows' do
    uploading do
      sign_in(data.admin)
      upload("Name,Done\nLaunch,true\n")
      assert_response :unprocessable_entity
      preview = upload("#{HEADER}\nApollo,Launch,true,,\nApollo,Launch,false,,\n")
      assert_equal %w[error error], preview['rows'].map { |r| r['kind'] }
      assert_match(/lines 2, 3/, row(preview, 2)['errors'].first)
    end
  end

  test "values as the form takes them: choices of yes and no in the person's language, times in their time zone, Download CSV's formula quote taken off, the form's own errors" do
    uploading do
      sign_in(data.admin)
      preview = upload(<<~CSV, headers: { 'vs-time-zone' => 'Asia/Ho_Chi_Minh' })
        #{HEADER}
        Apollo,'=Ignition,yes,,2027-01-04 09:30:00
        Apollo,Countdown,maybe,,
        Apollo,Fuel,false,lots,
        Apollo,Clock,false,,yesterday
        Apollo,,false,,
      CSV
      assert_equal 'new', row(preview, 2)['kind']
      assert_includes row(preview, 2)['changes'], [ 'Name', nil, '=Ignition' ]
      assert_equal [ 'Done: Not yes or no.' ], row(preview, 3)['errors']
      assert_equal 'error', row(preview, 4)['kind']
      assert_equal [ 'Due at: Not a date and time.' ], row(preview, 5)['errors']
      assert_equal 'error', row(preview, 6)['kind'] # (the key blank)
    end
  end

  test 'a nested list: every row under its parent, whose column the file never sets' do
    uploading do
      sign_in(data.admin)
      nesting = { parent: 'Project', parent_id: data[:project].id, association: 'tasks' }.to_json
      preview = upload("Project,Name,Done\nGemini,Burn,true\n", { '_nesting_' => nesting })
      assert_includes preview['kept'], 'Project'
      assert_equal 'new', row(preview, 2)['kind'] # (under Apollo: the file's Gemini left as it is)
      preview = upload("Name,Done\nBurn,true\nLaunch,true\n", { '_nesting_' => nesting })
      assert_equal %w[new changed], preview['rows'].map { |r| r['kind'] }
    end
  end

  test "applied: every row saved, one audit entry for the upload with each row's entry under it, the file gone" do
    uploading do
      sign_in(data.admin)
      preview = upload("#{HEADER}\nApollo,Launch,true,3,\nApollo,Landing,false,2,\n")
      answer = apply(preview)
      assert_response :ok
      assert_equal [ true, { 'new' => 1, 'changed' => 1, 'unchanged' => 0, 'error' => 0 } ], answer['_csv_upload_'].values_at('applied', 'counts')
      assert answer['_refresh_']
      assert_equal [ true, 3 ], data[:task].reload.values_at(:done, :priority)
      assert_equal 2, Task.find_by!(name: 'Landing', project: data[:project]).priority
      parent = VueScaffold::Audit.where(item_type: 'Task', message: 'csv_uploaded').sole
      assert_equal [ 'security', 2, 1, 1 ], [ parent.event, parent.meta['rows'], parent.meta['created'], parent.meta['changed'] ]
      assert_equal %w[created updated], VueScaffold::Audit.where(parent_id: parent.id, item_type: 'Task').order(:created_at).pluck(:event)
      assert_nil VueScaffold::Serialization::Pending.find(preview['upload'], user: data.admin, model: Task)
    end
  end

  test 'all or nothing: one row failing saves none, and says which lines' do
    uploading do
      sign_in(data.admin)
      preview = upload("#{HEADER}\nApollo,Launch,true,3,\nApollo,Fuel,maybe,,\n")
      answer = apply(preview)
      assert_equal false, answer['_csv_upload_']['applied']
      assert_includes answer.dig('_message_', 'text'), 'Line 3'
      assert_equal [ false, 1 ], data[:task].reload.values_at(:done, :priority)
      assert_equal 0, VueScaffold::Audit.where(message: 'csv_uploaded').count
    end
  end

  test 'checked again from scratch: a row changed since its preview fails the whole upload; a file not the one previewed is refused' do
    uploading do
      sign_in(data.admin)
      preview = upload("#{HEADER}\nApollo,Launch,true,3,\nApollo,Landing,false,,\n")
      data[:task].update!(priority: 5) # (someone else, meanwhile)
      answer = apply(preview)
      assert_equal false, answer['_csv_upload_']['applied']
      assert_equal [ 'Record values have been changed' ].size, row(answer['_csv_upload_'], 2)['errors'].size
      assert_equal 'error', row(answer['_csv_upload_'], 2)['kind']
      assert_equal 0, Task.where(name: 'Landing').count
      apply(preview, '_hash_' => '0' * 64)
      assert_response :unprocessable_entity
    end
  end

  test "a large file applies in the background, as the person, its result to their socket as an import's" do
    uploading do
      sign_in(data.member)
      silence_warnings { VueScaffold::Handler::CsvUpload.const_set(:INLINE_ROWS, 1) }
      preview = upload("#{HEADER}\nApollo,Launch,true,,\nApollo,Docking,false,,\n")
      answer = apply(preview)
      assert answer['_import_']
      assert_not data[:task].reload.done # (not yet)
      perform_enqueued_jobs(only: VueScaffold::CsvUploadJob)
      assert data[:task].reload.done
      assert_equal 1, Task.where(name: 'Docking').count
      assert_equal 'member', VueScaffold::Audit.where(message: 'csv_uploaded').sole.operator
    ensure
      silence_warnings { VueScaffold::Handler::CsvUpload.const_set(:INLINE_ROWS, 500) }
    end
  end

  test 'never for a visitor, whatever the Anonymous group may do' do
    uploading do
      open_to_visitors(Task, Project)
      upload("#{HEADER}\nApollo,Visit,false,,\n")
      assert_includes [ 401, 403 ], response.status
      assert_equal 0, Task.where(name: 'Visit').count
    end
  end

  test 'the preview dialog: its title, the rows to change (errors first), its button counting what it writes; no button while a row fails, nor with nothing to write' do
    uploading do
      sign_in(data.admin)
      preview = upload("#{HEADER}\nApollo,Launch,true,3,\nApollo,Landing,false,2,\nGemini,Orbit,false,,\n")
      assert_match(/\AUpload CSV: tasks.*\.csv\z/, preview['label'])
      assert_equal 'Upload 2 rows', preview['button']
      assert_includes preview['text'], 'Priority: 1 → 3'
      assert_includes preview['text'], '1 new, 1 changed, 1 unchanged, 0 with errors.'
      failing = upload("#{HEADER}\nApollo,Launch,maybe,,\nApollo,Landing,false,,\n")
      assert_nil failing['button']
      assert_match(/Error.*Done: Not yes or no\..*New/m, failing['text']) # (errors listed first)
      assert_nil upload("#{HEADER}\nGemini,Orbit,false,,\n")['button']
    end
  end

  test 'the round trip: Download CSV, one cell edited, uploaded: that row changed, every other unchanged' do
    with_tasks_config(list: { csv: true, csv_upload: { columns: %i[project name done priority due_at], key: %i[project name] } }) do
      sign_in(data.admin)
      data[:task].update!(due_at: Time.utc(2027, 1, 4, 9, 30))
      get '/en/tasks/download_csv'
      text = response.body.dup.force_encoding('UTF-8').delete_prefix("\uFEFF")
      edited = text.sub(/^Apollo,Launch,false,1,/, 'Apollo,Launch,false,4,')
      assert_not_equal text, edited
      preview = upload(edited)
      assert_equal({ 'new' => 0, 'changed' => 1, 'unchanged' => Task.count - 1, 'error' => 0 }, preview['counts'])
      assert_equal [ [ 'Priority', '1', '4' ] ], preview['rows'].find { |r| r['kind'] == 'changed' }['changes']
    end
  end

  test 'a file over the row limit or the size limit is refused before any row' do
    uploading do
      sign_in(data.admin)
      VueScaffold.config.csv_upload_limit = 1
      answer = upload("#{HEADER}\nApollo,A,false,,\nApollo,B,false,,\n")
      assert_response :unprocessable_entity
      assert_includes answer.dig('_message_', 'text'), 'more than 1 rows'
      VueScaffold.config.csv_upload_limit = 10_000
      VueScaffold.config.csv_upload_size = 10
      upload("#{HEADER}\nApollo,A,false,,\n")
      assert_response :unprocessable_entity
    ensure
      VueScaffold.config.csv_upload_limit = 10_000
      VueScaffold.config.csv_upload_size = 10 * 1024 * 1024
    end
  end

  test "a column the row's form doesn't take: fine when the file leaves it as the row has it, else an error" do
    with_tasks_config(list: { csv_upload: { columns: %i[project name done priority], key: %i[project name] } }, update: { columns: %i[name done] }) do
      sign_in(data.admin)
      preview = upload("Project,Name,Done,Priority\nApollo,Launch,true,1\nApollo,Launch2,false,7\n")
      assert_equal 'changed', row(preview, 2)['kind'] # (its priority, 1, as it is: the update form has none)
      preview = upload("Project,Name,Done,Priority\nApollo,Launch,true,2\n")
      assert_equal [ 'Can\'t be set on this row: Priority.' ], row(preview, 2)['errors']
    end
  end
end

