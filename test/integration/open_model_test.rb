require 'test_helper'

# A model opened to visitors: the Anonymous group holds every permission on
# it, so every session, signed in or not (signed-in users hold Anonymous's
# grants too), has full access to it, its audit trail, its recycle bin and
# its comments. A model Anonymous holds nothing on: a visitor gets 401 (the
# login dialog).
class OpenModelTest < ScaffoldTestCase
  setup do
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.open_notes (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, title varchar NOT NULL,
        created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL)
    SQL
    unless Object.const_defined?(:OpenNote)
      Object.const_set(:OpenNote, Class.new(ApplicationRecord) do
        self.table_name = 'public.open_notes'
        scaffold :auditing, :commenting # (opened to visitors: open_to_visitors)
        def to_label = title
      end)
    end
    OpenNote.instance_variable_set(:@vs_scaffolded, true)
    OpenNote.reset_column_information
    VueScaffold::Auditable.ensure_column(OpenNote)
    VueScaffold::Paths.reset!
    VueScaffold::Model.clear_configs
    open_to_visitors(OpenNote)
    @note = OpenNote.create!(title: 'first')
  end

  teardown do
    OpenNote.instance_variable_set(:@vs_scaffolded, false) # out of other tests' screens and menus
    VueScaffold::Paths.reset!
    %w[public.open_notes].each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) } # the tables went with the test
  end

  def path = '/en/open_notes'
  def nesting(association) = { parent: 'OpenNote', parent_id: @note.id, association: association }

  # A visitor: a session without a user, through the socket dispatcher.
  def visit(verb, request_path, params = {})
    @visitor ||= ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: {})
    params = params.to_h { |k, v| [ k.to_s, k.to_s.match?(/\A_(searching|sorting|pagination|nesting|refresh)_\z/) && !v.is_a?(String) ? v.to_json : v ] }
    result = VueScaffold::Cable::Dispatcher.new(session_record: @visitor, ip: '192.0.2.7', base_url: 'http://www.example.com', client: 'visitor')
                                         .call(path: request_path, verb: verb.to_s.upcase, params: params)
    Result.new(status: result.status, status_text: result.status_text, body: result.json.nil? ? nil : JSON.parse(result.json.to_json))
  end

  def signed_in(verb, request_path, params = {})
    unless @signed_in
      user = VueScaffold::User.create!(login: 'plain', name: 'Plain', email: 'plain@example.org', password: GemData::PASSWORD, enabled: true) # in no group
      sign_in(user)
      @signed_in = true
    end
    scaffold(verb, request_path, params)
  end

  def items(result) = result.body.dig('_scaffold_', 'items')

  [ :signed_in, :visit ].each do |who|
    test "full access to a public model (#{who == :visit ? 'not signed in' : 'signed in, in no group'}): records" do
      call = method(who)
      assert_equal 200, call.(:get, path).status
      assert_equal 1, items(call.(:get, path)).size
      assert_equal 200, call.(:get, "#{path}/#{@note.id}").status
      assert_equal 201, call.(:post, path, { title: 'second' }).status
      assert_equal 200, call.(:put, "#{path}/#{@note.id}", { title: 'changed' }).status
      assert_equal 'changed', @note.reload.title
      second = OpenNote.find_by!(title: 'second')
      assert_equal 200, call.(:delete, "#{path}/#{second.id}").status
      assert_not OpenNote.exists?(second.id)
    end

    test "full access to a public model (#{who == :visit ? 'not signed in' : 'signed in, in no group'}): audit trail and recycle bin" do
      call = method(who)
      call.(:put, "#{path}/#{@note.id}", { title: 'changed' })
      audits = call.(:get, '/en/audits', { _nesting_: nesting('audits') })
      assert_equal 200, audits.status
      assert_operator items(audits).size, :>=, 2 # created, updated
      assert_equal 200, call.(:delete, "#{path}/#{@note.id}").status
      bin = call.(:get, "#{path}/recycle_list")
      assert_equal 200, bin.status
      audit_id = items(bin).first['id']
      assert_equal 200, call.(:post, "#{path}/#{audit_id}/recycle_recover").status
      assert OpenNote.exists?(@note.id)
    end

    test "full access to a public model (#{who == :visit ? 'not signed in' : 'signed in, in no group'}): comments" do
      call = method(who)
      other = VueScaffold::Comment.create!(commentable: @note, text: 'by someone else', user: data.admin)
      created = call.(:post, '/en/comments', { _nesting_: nesting('notes'), text: 'mine', commentable_id: @note.id, commentable_type: 'OpenNote' })
      assert_equal 201, created.status
      mine = VueScaffold::Comment.find_by!(text: 'mine')
      if who == :visit
        assert_nil mine.user_id # a visitor's note has no author
      else
        assert_equal VueScaffold::User.find_by!(login: 'plain').id, mine.user_id
      end
      notes = call.(:get, '/en/comments', { _nesting_: nesting('notes') })
      assert_equal 200, notes.status
      assert_equal 2, items(notes).size
      assert_includes [ 401, 403, 404 ], call.(:put, "/en/comments/#{other.id}", { text: 'edited', lock_version: other.lock_version }).status # someone else's: only its author edits it
      assert_equal 'by someone else', other.reload.text
      if who == :visit # a visitor's note has no author: whoever may comment on and update the record edits it (the Anonymous group may)
        assert_equal 200, call.(:put, "/en/comments/#{mine.id}", { text: 'mine, edited', lock_version: mine.reload.lock_version }).status
      else # a signed-in author edits theirs
        assert_equal 200, call.(:put, "/en/comments/#{mine.id}", { text: 'mine, edited', lock_version: mine.reload.lock_version }).status
      end
      # delete: "comment" + delete on the record (the Anonymous group holds both here), any note, as for any group
      assert_equal 200, call.(:delete, "/en/comments/#{other.id}", { lock_version: other.reload.lock_version }).status
      assert_equal 200, call.(:delete, "/en/comments/#{mine.id}", { lock_version: mine.reload.lock_version }).status
      assert_not VueScaffold::Comment.exists?(mine.id)
    end
  end

  test 'other models (authorization by default) still refuse visitors: 401, which opens the login dialog' do
    assert_equal 401, visit(:get, '/en/projects').status
    assert_equal 401, visit(:get, "/en/projects/#{data[:project].id}").status
    assert_equal 0, VueScaffold::Audit.authorized_query(nil).where(item_type: 'Project').count # their audit trail too
    assert_equal 0, VueScaffold::Comment.authorized_query(nil).where(commentable_type: 'Project').count
    assert_equal 401, visit(:post, '/en/comments', { _nesting_: { parent: 'Project', parent_id: data[:project].id, association: 'notes' },
                                                    text: 'nope', commentable_id: data[:project].id, commentable_type: 'Project' }).status
  end

  test "a visitor's menu offers Sign in, which asks for the login" do
    navbar = visit(:get, path).body['_navbar_']
    sign_in_item = navbar['start'].last
    assert_equal 'Sign in', sign_in_item['label']
    assert_equal 401, visit(:get, sign_in_item['url']).status
  end

  test 'a signed-in session that expired is asked to sign in again, not taken for a visitor' do
    user = VueScaffold::User.create!(login: 'expired', name: 'Expired', email: 'expired@example.org', password: GemData::PASSWORD, enabled: true)
    @visitor = ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16),
                                                           data: { 'user_id' => user.id, 'timestamp' => (Time.now - VueScaffold::Security.timeout - 60).to_i })
    assert_equal 401, visit(:get, path).status
  end
end
