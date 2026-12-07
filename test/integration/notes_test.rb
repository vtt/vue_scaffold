require 'test_helper'

# Notes on records (scaffold :commenting): a Notes count in the list that
# opens the record's notes nested under its row; adding one needs the
# "comment" permission on the record.
class NotesTest < ScaffoldTestCase
  def project = data[:project]
  def nesting = { parent: 'Project', parent_id: project.id, association: 'notes' }

  def grant_comment
    data[:group].permissions.create!(name: 'comment', item: project, permissible_self: true, permissible_descendants: false)
    bump(data.member)
  end

  def add_note(text) = scaffold(:post, '/en/comments', { _nesting_: nesting, text: text, commentable_id: project.id, commentable_type: 'Project' })

  def row(path, id) = items(scaffold(:get, path)).find { |i| i['id'] == id }

  def nested_actions(params) = scaffold(:get, '/en/comments', { _nesting_: params }).body.dig('_scaffold_', 'config', 'actions')

  test 'the list counts the notes a user may read' do
    grant_comment
    sign_in(data.member)
    cell = row('/en/projects', project.id)['notes']
    assert_equal 1, cell['value'] # the admin's note on the project
    assert cell['link']           # opens them
  end

  test 'the Notes column shows only to users who may comment in the model' do
    sign_in(data.member) # reads projects, comments nowhere
    config = scaffold(:get, '/en/projects').body.dig('_scaffold_', 'config')
    assert_not_includes config['list']['columns'], 'notes'
    assert_not config['columns'].key?('notes')
    assert_nil row('/en/projects', project.id)['notes']
    show = scaffold(:get, "/en/projects/#{project.id}").body.dig('_panel_', 'components').map { |c| c['column'] }
    assert_not_includes show, 'notes'
    assert_not_includes scaffold(:get, '/en/groups').body.dig('_scaffold_', 'config', 'list', 'columns'), 'notes' # the gem's models: site admins only
    grant_comment # on one project: the column comes back for the model
    assert_includes scaffold(:get, '/en/projects').body.dig('_scaffold_', 'config', 'list', 'columns'), 'notes'
    reset!; sign_in(data.admin)
    assert_includes scaffold(:get, '/en/groups').body.dig('_scaffold_', 'config', 'list', 'columns'), 'notes'
  end

  test 'adding a note needs the comment permission on the record' do
    sign_in(data.member)
    assert_not nested_actions(nesting).key?('create') # no New without the permission
    assert_equal 403, add_note('not allowed').status

    grant_comment
    assert nested_actions(nesting).key?('create')
    assert_equal 201, add_note('Review in March').status
    note = VueScaffold::Comment.find_by!(text: 'Review in March')
    assert_equal [ project, data.member ], [ note.commentable, note.user ] # the author is whoever is signed in
  end

  test "a new note's form refreshes its record list for the type chosen, in the nesting it was opened in" do
    # Users > a user's Comments > New: picking a Commentable type asks for its records
    sign_in(data.admin)
    user_comments = { parent: 'VueScaffold::User', parent_id: data.admin.id, association: 'comments' }
    form = scaffold(:get, '/en/comments/new', { _nesting_: user_comments })
    assert_equal 200, form.status
    refresh_params = form.body.dig('_panel_', 'refresh_params')
    assert_equal({ '_nesting_' => user_comments.stringify_keys }, refresh_params)
    refresh = refresh_params.merge('_refresh_' => { commentable_type: { value: 'Project' }, commentable_id: { value: nil }, text: { value: nil } }.to_json)
    result = scaffold(:get, '/en/comments/new', refresh)
    assert_equal 200, result.status
    records = result.body.dig('_panel_', 'components').find { |c| c['column'] == 'commentable' }
    assert_equal [ 'Apollo', 'Gemini' ], records.dig('options', 'select').map(&:last).sort
    assert_equal false, records.dig('options', 'is_loading')
    assert_equal 403, scaffold(:get, '/en/comments/new', { _refresh_: refresh['_refresh_'] }).status # without it: refused
  end

  test "on the gem's own models (users, groups, ...) whoever may update a record may comment on it" do
    data[:membership].update!(role: VueScaffold::Membership::MANAGER) # the member manages the team: edits its users
    teammate = user('teammate'); VueScaffold::Membership.create!(user: teammate, group: data[:group], enabled: true)
    outsider = user('outsider'); VueScaffold::Membership.create!(user: outsider, group: data[:other_group], enabled: true)
    bump(data.member)
    sign_in(data.member)
    assert_includes scaffold(:get, '/en/users').body.dig('_scaffold_', 'config', 'list', 'columns'), 'notes'
    on = ->(record) { { _nesting_: { parent: 'VueScaffold::User', parent_id: record.id, association: 'notes' }, text: 'Hi', commentable_id: record.id, commentable_type: 'VueScaffold::User' } }
    assert teammate.authorized_for?(data.member, 'update')
    assert_equal 201, scaffold(:post, '/en/comments', on.(teammate)).status
    assert_not outsider.authorized_for?(data.member, 'update')
    assert_includes [ 403, 404 ], scaffold(:post, '/en/comments', on.(outsider)).status
    # a plain member updates no group: no Notes on Groups
    data[:membership].update!(role: VueScaffold::Membership::MEMBER)
    bump(data.member)
    assert_not_includes scaffold(:get, '/en/groups').body.dig('_scaffold_', 'config', 'list', 'columns'), 'notes'
  end

  test "a plain member comments on their own user record, and replies to others' comments there" do
    by_admin = VueScaffold::Comment.create!(user: data.admin, commentable: data.member, text: 'Welcome aboard')
    sign_in(data.member)
    own = { _nesting_: { parent: 'VueScaffold::User', parent_id: data.member.id, association: 'notes' }, text: 'Thanks', commentable_id: data.member.id, commentable_type: 'VueScaffold::User' }
    assert_equal 201, scaffold(:post, '/en/comments', own).status
    reply = { _nesting_: { parent: 'VueScaffold::Comment', parent_id: by_admin.id, association: 'notes' }, text: 'Glad to be here', commentable_id: by_admin.id, commentable_type: 'VueScaffold::Comment' }
    assert_equal 201, scaffold(:post, '/en/comments', reply).status
    assert_equal [ data.member ], VueScaffold::Comment.where(commentable: by_admin).map(&:user)
  end

  test 'the Comments screen itself offers no New: notes are added on their record' do
    sign_in(data.admin)
    assert_not scaffold(:get, '/en/comments').body.dig('_scaffold_', 'config', 'actions').key?('create')
  end

  test 'a record with no notes yet still opens them when the user may add one' do
    VueScaffold::Comment.where(commentable: project).delete_all
    grant_comment # on Apollo only
    sign_in(data.member)
    assert row('/en/projects', project.id)['notes']['link']
    gemini = data[:other_project]
    data[:group].permissions.create!(name: 'read', item: gemini, permissible_self: true, permissible_descendants: false)
    bump(data.member)
    assert_not row('/en/projects', gemini.id)['notes']['link'] # read, no comment: nothing to open
  end

  test 'only its author edits a note; who may delete the record (and comment) deletes it; without comment, no notes' do
    grant_comment
    sign_in(data.member)
    add_note('mine')
    mine = VueScaffold::Comment.find_by!(text: 'mine')
    theirs = data[:comment] # by the admin
    assert mine.authorized_for?(data.member, 'update')
    assert_equal true, mine.authorized_for?(data.member, 'delete')
    # someone else's note: never edited by another (site admins excepted)
    assert_not theirs.authorized_for?(data.member, 'update')
    assert theirs.authorized_for?(data.admin, 'update')
    editor = user('editor')
    editors = VueScaffold::Group.create!(name: 'Editors', enabled: true)
    %w[read comment update].each { |name| editors.permissions.create!(name: name, item: data[:project], permissible_self: true) }
    VueScaffold::Membership.create!(user: editor, group: editors, enabled: true)
    assert_not theirs.authorized_for?(editor.reload, 'update')  # may change the record, not what the admin wrote
    assert_not theirs.authorized_for?(editor, 'delete')         # nor remove it: that takes delete on the record
    editors.permissions.create!(name: 'delete', item: data[:project], permissible_self: true)
    bump(editor)
    assert theirs.authorized_for?(editor.reload, 'delete')
    # without comment on the record, notes are closed to them, their own included
    data[:group].permissions.where(name: 'comment').destroy_all
    bump(data.member)
    member = data.member.reload
    assert_not mine.reload.authorized_for?(member, 'update')
    assert_not mine.authorized_for?(member, 'delete')
    assert_not mine.authorized_for?(member, 'read')
    assert_not_includes VueScaffold::Comment.authorized_query(member).pluck(:text), 'mine'
  end

  test "the gem's users: notes read by who reads the user, added by who may update them" do
    loner = user('loner')
    note = VueScaffold::Comment.create!(user: data.admin, commentable: data.member, text: 'Admin note about member')
    teammate = user('teammate')
    VueScaffold::Membership.create!(user: teammate, group: data[:group], enabled: true) # reads the member, may not update them
    assert note.authorized_for?(teammate.reload, 'read')
    assert_includes VueScaffold::Comment.authorized_query(teammate).pluck(:text), 'Admin note about member'
    assert_not VueScaffold::Comment.new(commentable: data.member, text: 'x').authorized_for?(teammate, 'create')
    assert VueScaffold::Comment.new(commentable: data.member, text: 'x').authorized_for?(data.member, 'create') # about themselves
    assert_not note.authorized_for?(loner, 'read') # not in their groups
  end

  test "the comments' recycle bin shows only the deleted notes the user may still delete" do
    grant_comment
    theirs = VueScaffold::Comment.create!(user: data.admin, commentable: project, text: 'Admin note, deleted')
    mine = VueScaffold::Comment.create!(user: data.member, commentable: project, text: 'Member note, deleted')
    VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.admin) { theirs.destroy!; mine.destroy! }
    deleted = ->(user) { items(as(user) && scaffold(:get, '/en/comments/recycle_list')).to_a.map { |row| row.dig('text', 'value') } }
    assert_equal [ 'Member note, deleted' ], deleted.(data.member) # their own; not the admin's (they may not delete the project)
    assert_equal [ 'Admin note, deleted', 'Member note, deleted' ], deleted.(data.admin).sort
  end

  test 'a user removes notes about themselves, but cannot rewrite them' do
    loner = user('loner')
    note = VueScaffold::Comment.create!(user: data.admin, commentable: loner, text: 'Admin note about loner')
    sign_in(loner)
    assert_includes [ 403, 404 ], scaffold(:put, "/en/comments/#{note.id}", { text: 'Rewritten' }).status
    assert_equal 'Admin note about loner', note.reload.text
    deleted = scaffold(:delete, "/en/comments/#{note.id}", { lock_version: note.reload.lock_version })
    assert_equal 200, deleted.status
    assert_not VueScaffold::Comment.exists?(note.id), deleted.body['_message_'].inspect
  end

  # --- replies: notes on notes, at any depth, from several users ---

  def reader
    @reader ||= user('reader').tap { |u| VueScaffold::Membership.create!(user: u, group: data[:group], enabled: true) } # reads the project, may not comment
  end

  def reply(to, text)
    scaffold(:post, '/en/comments', { _nesting_: { parent: 'VueScaffold::Comment', parent_id: to.id, association: 'notes' }, text: text, commentable_id: to.id, commentable_type: 'VueScaffold::Comment' })
  end

  test 'replies to a note, and replies to replies, need comment on the record at the top' do
    note = data[:comment]
    sign_in(data.member)
    assert_equal 403, reply(note, 'not yet').status
    grant_comment
    assert nested_actions({ parent: 'VueScaffold::Comment', parent_id: note.id, association: 'notes' }).key?('create') # New in the note's replies
    assert_equal 201, reply(note, 'first reply').status
    first = VueScaffold::Comment.find_by!(text: 'first reply')
    assert_equal 201, reply(first, 'reply to the reply').status
    deeper = VueScaffold::Comment.find_by!(text: 'reply to the reply')
    assert_equal 201, reply(deeper, 'three levels down').status
    assert_equal [ first, note ], [ deeper.commentable, first.commentable ]
    assert_equal project, VueScaffold::Comment.find_by!(text: 'three levels down').thread_root
  end

  test 'a note has replies from several users, each with replies of its own' do
    grant_comment
    sign_in(data.member)
    reply(data[:comment], 'from the member')
    as(data.admin)
    reply(data[:comment], 'from the admin')
    reply(VueScaffold::Comment.find_by!(text: 'from the member'), 'admin answers the member')
    replies = data[:comment].notes.order(:created_at)
    assert_equal [ 'from the member', 'from the admin' ], replies.map(&:text)
    assert_equal [ data.member, data.admin ], replies.map(&:user)
    assert_equal [ 'admin answers the member' ], replies.first.notes.map(&:text)
  end

  test 'whoever may read the record (and comment) reads the whole thread, also replies added later' do
    grant_comment
    sign_in(data.member)
    reply(data[:comment], 'early reply')
    assert_includes VueScaffold::Comment.authorized_query(reader).pluck(:text), 'early reply' # someone else's reply
    reply(VueScaffold::Comment.find_by!(text: 'early reply'), 'late reply')
    assert_includes VueScaffold::Comment.authorized_query(reader).pluck(:text), 'late reply'  # no stale cache
    # the team's comment grant goes: the thread goes with it (a permissible model's notes need comment)
    data[:group].permissions.where(name: 'comment').destroy_all
    bump(reader)
    assert_not VueScaffold::Comment.find_by!(text: 'late reply').authorized_for?(reader.reload, 'comment')
    assert_not_includes VueScaffold::Comment.authorized_query(reader).pluck(:text), 'late reply'
  end

  test 'the thread stays hidden from those who may not read the record' do
    outsider = user('outsider')
    grant_comment
    sign_in(data.member)
    reply(data[:comment], 'internal')
    assert_not_includes VueScaffold::Comment.authorized_query(outsider).pluck(:text), 'internal'
  end

  test 'a note row counts its replies and opens them' do
    grant_comment
    sign_in(data.member)
    reply(data[:comment], 'one')
    reply(data[:comment], 'two')
    cell = items(scaffold(:get, '/en/comments', { _nesting_: nesting })).find { |i| i['id'] == data[:comment].id }['notes']
    assert_equal [ 2, true ], [ cell['value'], cell['link'] ]
  end

  test 'deleting a note deletes its replies with it' do
    grant_comment
    sign_in(data.member)
    reply(data[:comment], 'child')
    reply(VueScaffold::Comment.find_by!(text: 'child'), 'grandchild')
    as(data.admin)
    result = scaffold(:delete, "/en/comments/#{data[:comment].id}", { lock_version: data[:comment].reload.lock_version })
    assert_equal 200, result.status
    assert_nil result.body['_message_']
    assert_empty VueScaffold::Comment.where(text: %w[child grandchild])
    assert_equal 3, VueScaffold::Audit.where(event: 'deleted', item_type: 'VueScaffold::Comment').count # each recoverable from the recycle bin
  end

  test "a deleted user's notes stay, their name struck through; replies under them stay; still editable; a visitor's note: Anonymous" do
    writer = user('writer')
    note = VueScaffold.trusted_write { VueScaffold::Comment.create!(user: writer, commentable: project, text: 'Writer note') }
    reply = VueScaffold.trusted_write { VueScaffold::Comment.create!(user: data.admin, commentable: note, text: 'A reply') }
    VueScaffold.trusted_write { writer.destroy! }
    note.reload
    assert_nil note.user_id
    assert_equal({ 'name' => 'Writer', 'login' => 'writer' }, note.data['author'])
    assert VueScaffold::Comment.exists?(reply.id)
    sign_in(data.admin)
    cell = items(scaffold(:get, '/en/comments')).find { |i| i['id'] == note.id }['user']
    assert_equal '<s title="Deleted user">Writer</s>', cell['html']
    assert_equal false, cell['link']
    VueScaffold.trusted_write { note.update!(text: 'Edited later') } # (no author needed once written)
    visitor = VueScaffold::Comment.new(commentable: project, text: 'From a visitor')
    visitor.save!(validate: false)
    assert_equal 'Anonymous', items(scaffold(:get, '/en/comments')).find { |i| i['id'] == visitor.id }['user']['value']
  end
end

