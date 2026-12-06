require 'test_helper'

# The built-in Anonymous group: visitors (nobody signed in) hold its grants,
# signed-in users too. Site admins manage it like any group; nobody deletes
# or renames it, nests it, or joins it, and only site admins grant to it.
class AnonymousGroupTest < ScaffoldTestCase
  def anonymous = VueScaffold::Group.unscoped.find(VueScaffold::Models::Group::ANONYMOUS_ID)
  def grant(name, item, **flags) = anonymous.permissions.create!({ name: name, enabled: true, permissible_self: true, permissible_descendants: false }.merge(item.is_a?(Class) ? { item_type: item.name } : { item: item }).merge(flags))

  test 'it is there, with its fixed id (outside the UUIDv7 space the database draws from)' do
    VueScaffold::Group.ensure_anonymous!
    assert_equal 'Anonymous', anonymous.name
    assert anonymous.enabled
    assert_equal '0', VueScaffold::Models::Group::ANONYMOUS_ID[14]                     # (version digit 0: a generated id has 7)
    assert_equal '7', VueScaffold::Group.create!(name: 'Fresh', enabled: true).id[14]
  end

  test "nobody deletes, renames or nests it, nor joins it, site admins included" do
    group = anonymous
    assert_not group.destroy
    assert_not group.authorized_for?(data.admin, 'delete')                           # (no Delete offered)
    assert_not group.update(name: 'Visitors')
    assert_not group.reload.update(parent: data[:top])
    assert_not VueScaffold::Group.new(name: 'Below', parent_id: group.id, enabled: true).save
    assert_not group.reload.authorized_column_for?(data.admin, 'update', 'name')
    assert_not VueScaffold::Membership.new(user: data.member, group: group, enabled: true).save
    VueScaffold::Membership.new(user: data.member, group: group, enabled: true).save(validate: false) # (a save that skips validation, an import)
    assert_not VueScaffold::Membership.exists?(group_id: group.id)
    assert_not VueScaffold::Group.add_user_authorized_for?(data.admin, group)
    assert group.reload.update(description: 'Our visitors', enabled: true)          # the rest: as any group (site admins)
  end

  test "only site admins grant to it: a group manager can't reach it" do
    data[:membership].update!(role: VueScaffold::Membership::ADMIN)                  # the member administers Apollo's team
    grant = VueScaffold::Permission.new(group: anonymous, name: 'read', item_type: 'Project', permissible_self: true, enabled: true)
    assert_not grant.authorized_for?(data.member.reload, 'create')
    assert grant.authorized_for?(data.admin, 'create')
  end

  test 'visitors hold what it is granted: nothing, a whole table, or single records' do
    assert_empty Project.authorized_query(nil).to_a                                  # nothing granted: nothing
    assert_not data[:project].authorized_for?(nil)
    grant('read', data[:project])                                                    # one record
    assert_equal [ data[:project].id ], Project.authorized_query(nil).pluck(:id)
    assert_not data[:project].authorized_for?(nil, 'update')                         # read only
    grant('read', Project)                                                           # the whole table
    assert_equal Project.count, Project.authorized_query(nil).count
    assert_not data[:other_task].authorized_for?(nil)                                # (Task: not granted)
  end

  test 'signed-in users hold its grants too, at once when they change' do
    outsider = user('outsider')                                                      # in no group
    assert_not data[:other_project].authorized_for?(outsider)
    permission = grant('read', data[:other_project])
    assert data[:other_project].authorized_for?(outsider.reload)                     # (cached rights rebuilt)
    assert data[:other_project].authorized_for?(nil)
    permission.update!(enabled: false)
    assert_not data[:other_project].authorized_for?(outsider.reload)
    assert_not data[:other_project].authorized_for?(nil)
    permission.update!(enabled: true)
    assert data[:other_project].authorized_for?(nil)
    anonymous.update!(enabled: false)                                                # the group off: nobody holds it
    assert_not data[:other_project].authorized_for?(nil)
  end

  test "the platform's models refuse visitors, whatever it holds" do
    %w[VueScaffold::User VueScaffold::Group VueScaffold::Membership VueScaffold::Permission VueScaffold::Session].each do |model|
      grant('read', model.constantize)
      assert_empty model.constantize.authorized_query(nil).to_a, model
    end
    assert_not data.member.authorized_for?(nil)
  end

  test 'visitors are nobody: no id, never a site admin, a member of no group' do
    visitor = VueScaffold.anonymous
    assert_nil visitor.id
    assert_not VueScaffold.admin_user?(visitor)
    assert_empty visitor.group_ids
    assert_equal [ VueScaffold::Models::Group::ANONYMOUS_ID ], visitor.grant_group_ids
  end

  test "a site admin's export of groups lands its grants on the site's Anonymous" do
    grant('read', Project)
    sign_in(data.admin)
    get '/en/groups/serialize_all'
    file = response.body
    VueScaffold::Permission.where(group_id: anonymous.id).delete_all # (the grants gone from this site)
    upload = Tempfile.new([ 'groups', '.vsdump' ]); upload.write(file); upload.close
    post '/en/groups/deserialize', params: { files: [ Rack::Test::UploadedFile.new(upload.path, 'application/octet-stream') ] }
    assert_equal 'is-success', import_answer.dig('_message_', 'css_class')
    assert anonymous.permissions.exists?(name: 'read', item_type: 'Project')
    assert_equal 1, VueScaffold::Group.unscoped.where(name: 'Anonymous').count       # the same group, not a second one
  end

  test "notes: a visitor is nobody's author; anonymous notes are edited with comment + update on the record, named ones by their author only" do
    project = data[:project]
    grant('read', project)
    grant('comment', project)
    named = VueScaffold::Comment.create!(commentable: project, text: 'by the admin', user: data.admin)
    anon = VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: nil) { VueScaffold::Comment.create!(commentable: project, text: 'by a visitor') }
    assert_nil anon.user_id
    assert anon.authorized_for?(nil, 'read')
    assert_not anon.authorized_for?(nil, 'update')                                   # no update on the record: no edit
    assert_not anon.authorized_for?(nil, 'delete')                                   # nor delete
    grant('update', project)
    assert anon.reload.authorized_for?(nil, 'update')                                # an anonymous note: comment + update
    assert_not named.authorized_for?(nil, 'update')                                  # a named note: its author only
    member = data.member
    VueScaffold::Permission.create!(group: data[:group], name: 'comment', item: project, permissible_self: true, enabled: true)
    VueScaffold::Permission.where(group: data[:group], name: 'update', item: project).destroy_all
    VueScaffold::Permission.create!(group: data[:group], name: 'update', item: project, permissible_self: true, permissible_descendants: true, enabled: true) # (update on the project itself)
    assert anon.authorized_for?(member.reload, 'update')                             # members too, the same rule
    assert_not named.authorized_for?(member, 'update')
    assert_not VueScaffold::Comment.authorized_query(nil, 'update').where(user_id: data.admin.id).exists? # (no user_id nil = nil match)
    grant('delete', project)
    assert named.authorized_for?(nil, 'delete')                                      # delete: comment + delete on the record
  end

  test "dropdowns of the gem's models list visitors nothing past their rules" do
    %w[Language Permission Configuration Translation].each do |model|
      assert_empty "VueScaffold::#{model}".constantize.to_label(nil), model
    end
  end

  test "a visitor's write is audited with the address and nobody's name: shown as Anonymous (the system: no address)" do
    grant('read', Project); grant('update', Project)
    project = data[:project]
    assert_equal 200, visit(:put, "/en/projects/#{project.id}", { name: 'Apollo by a visitor', lock_version: project.lock_version }).status
    assert_equal 'Apollo by a visitor', project.reload.name
    audit = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: project.id, event: 'updated').order(:created_at).last
    assert_nil audit.operator
    assert audit.ip_address.present?
    VueScaffold::Audit.set(ip_address: nil, user_id: nil, user_login: nil) { project.update!(name: 'Apollo by a job') } # (a job: no request)
    system = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: project.id, event: 'updated').order(:created_at).last
    assert_nil system.ip_address
    sign_in(data.admin)
    rows = items(scaffold(:get, '/en/audits', { _pagination_: { size: 100 } }))
    shown = ->(entry) { rows.find { |row| row['id'] == entry.id }&.dig('operator', 'value') }
    assert_equal 'Anonymous', shown.(audit)
    assert_equal 'System', shown.(system)
  end


  class PlainVault < ActiveRecord::Base # (a model of the app's, not scaffolded: takes no notes)
    self.table_name = 'vaults'
  end

  test "notes go only on records of models that take them, whatever a request names" do
    grant('read', data[:project]); grant('comment', data[:project])
    vault = Vault.create!(name: 'secret')
    nesting = { parent: 'Project', parent_id: data[:project].id, association: 'notes' }.to_json
    %w[AnonymousGroupTest::PlainVault Vault].each do |type|
      result = visit(:post, '/en/comments', { _nesting_: nesting, text: 'planted', commentable_id: vault.id, commentable_type: type })
      assert_not_equal 201, result.status, type
    end
    assert_not VueScaffold::Comment.unscoped.exists?(commentable_id: vault.id)
  end

  test "visitors' menus follow Anonymous's grants at once" do
    labels = -> { VueScaffold::ClientPayload.build(user: nil, current_user: nil)['_navbar_'].to_s }
    assert_no_match(/Projects/, labels.())
    grant('read', Project)
    assert_match(/Projects/, labels.())
  end

  test "nobody cancels an upload they don't own; a request without a session owns nothing" do
    pending = VueScaffold::Serialization::Pending
    token = SecureRandom.hex(16)
    File.write(pending.path(token), 'x'); pending.send(:write_meta, token, 'user' => pending.owner_key('visitor one'), 'model' => 'Project')
    pending.cancel(token, nil)
    pending.cancel(token, 'visitor two')
    assert File.exist?(pending.path(token))
    pending.cancel(token, 'visitor one')
    assert_not File.exist?(pending.path(token))
  end

  test "the platform's screens answer visitors 401, never an error" do
    %w[users groups memberships permissions sessions].each do |path|
      [ "/en/#{path}", ("/en/#{path}/new" unless path == 'sessions') ].compact.each do |url| # (a new session: signing in)
        assert_includes [ 401, 403, 404 ], visit(:get, url).status, url
      end
    end
  end

  test "a visitor who can read nothing audited has no Audits screen, even with deleted notes about" do
    note = VueScaffold::Comment.create!(commentable: data[:project], text: 'gone', user: data.member)
    note.destroy!
    assert_not VueScaffold::Audit.authorized_for?(nil, 'read')
    assert_includes [ 401, 403 ], visit(:get, '/en/audits').status
  end

  test "visitors see what changed, never who changed it nor from where: no operator, address, location, created or updated by" do
    grant('read', Project); grant('update', Project)
    project = data[:project]
    editor = user('zelda-editor')
    VueScaffold::Audit.set(ip_address: '203.0.113.7', user_id: editor.id, user_login: editor.login) { project.update!(name: 'Apollo II') }
    list = visit(:get, '/en/audits')
    columns = list.body.dig('_scaffold_', 'config', 'list', 'columns')
    assert_includes columns, 'event'
    assert_empty columns & %w[operator location ip_address]
    rows = items(list)
    assert rows.any?
    rows.each { |row| assert_empty row.keys & %w[operator location ip_address] }
    assert_no_match(/#{editor.login}|203\.0\.113/, list.body.to_json)
    hit = visit(:get, '/en/audits', { _searching_: { columns: {}, text: editor.login } })
    miss = visit(:get, '/en/audits', { _searching_: { columns: {}, text: 'zz-nobody-zz' } })
    assert_equal items(hit).size, items(miss).size                                # (searching by who: ignored, no oracle)
    projects = visit(:get, '/en/projects')
    assert_not_includes projects.body.dig('_scaffold_', 'config', 'list', 'columns'), 'updated_by'
    assert_no_match(/#{editor.login}/, projects.body.to_json)
    show = visit(:get, "/en/projects/#{project.id}")
    assert_nil show.body.dig('_panel_', 'components').find { |c| %w[updated_by created_by].include?(c['column']) }
    entry = VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: project.id, event: 'updated').order(:created_at).last
    details = visit(:get, "/en/audits/#{entry.id}/details")
    assert_no_match(/#{editor.login}/, details.body.to_json)
    preview = visit(:put, "/en/audits/#{entry.id}/restore", { _nesting_: { parent: 'Project', parent_id: project.id, association: 'audits' }, _preview_: true })
    assert preview.body.dig('_preview_', 'text').present?
    assert_no_match(/#{editor.login}|Anonymous|System/, preview.body.dig('_preview_', 'text'))
    sign_in(data.member)                                                           # signed in: all of it, as before
    member_columns = scaffold(:get, '/en/audits').body.dig('_scaffold_', 'config', 'list', 'columns')
    assert_includes member_columns, 'operator'
    assert_includes member_columns, 'location'
  end

  test "visitors read notes anonymously: no author, not searched or sorted by it" do
    project = data[:project]
    grant('read', project); grant('comment', project)
    author = user('quill-author')
    VueScaffold::Comment.create!(commentable: project, text: 'a signed note', user: author)
    nesting = { parent: 'Project', parent_id: project.id, association: 'notes' }.to_json
    list = visit(:get, '/en/comments', { _nesting_: nesting })
    assert_includes items(list).map { |row| row.dig('text', 'value') }, 'a signed note'
    assert_not_includes list.body.dig('_scaffold_', 'config', 'list', 'columns'), 'user'
    assert_no_match(/quill-author|Quill-author|#{author.id}/, list.body.to_json)
    note = VueScaffold::Comment.find_by!(text: 'a signed note')
    show = visit(:get, "/en/comments/#{note.id}", { _nesting_: nesting })
    assert_no_match(/quill-author|Quill-author|#{author.id}/, show.body.to_json)
    sign_in(data.admin)
    assert_includes scaffold(:get, '/en/comments', { _nesting_: nesting }).body.dig('_scaffold_', 'config', 'list', 'columns'), 'user' # (signed in: the author)
  end
end
