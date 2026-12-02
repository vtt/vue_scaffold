require 'test_helper'

# Restoring a record to a version from its audit trail: an ordinary edit
# (validations, lock version, authorization), recorded as "restored" so it
# can be undone; only what users edit, never secrets.
class RestoreTest < ScaffoldTestCase
  def entries(record) = VueScaffold::Audit.unscoped.where(item_type: record.class.name, item_id: record.id).order(:created_at)
  def entry(record, event, **attributes) = entries(record).where(event: event).to_a.find { |a| attributes.all? { |k, v| a.data['attributes'][k.to_s] == v } }

  def restore(audit, record = audit.item, **params)
    scaffold(:put, "/en/audits/#{audit.id}/restore", { _nesting_: { parent: record.class.name, parent_id: record.id, association: 'audits' } }.merge(params))
  end

  def project = data[:project]

  setup do
    project.update!(budget: 10)
    project.update!(budget: 20)
    project.update!(budget: 30, description: 'Third')
  end

  test 'a record goes back to a version, and the restore is recorded' do
    sign_in(data.admin)
    result = restore(entry(project, 'updated', budget: 20))
    assert_equal 200, result.status, result.body.inspect
    assert_equal [ 20, nil ], [ project.reload.budget, project.description ]
    assert_match(/Budget: 30 → 20/, result.body.dig('_message_', 'text'))
    restored = entries(project).last
    assert_equal 'restored', restored.event
    assert_equal entry(project, 'updated', budget: 20).id, restored.meta['restored_from']
    assert_equal [ 30, 20 ], restored.data['changes']['budget']
  end

  test 'a restore is undone by restoring the version before it' do
    sign_in(data.admin)
    restore(entry(project, 'updated', budget: 20))
    assert_equal 200, restore(entry(project, 'updated', budget: 30)).status
    assert_equal [ 30, 'Third' ], [ project.reload.budget, project.description ]
    assert_equal 200, restore(entries(project).where(event: 'restored').first).status # a restored entry is a version too
    assert_equal 20, project.reload.budget
  end

  test 'the created entry is the first version' do
    sign_in(data.admin)
    restore(entry(project, 'created'))
    assert_nil project.reload.budget
  end

  test 'nothing to change: said so, nothing recorded' do
    sign_in(data.admin)
    count = entries(project).count
    result = restore(entries(project).where(event: 'updated').last)
    assert_match(/already as in this version/, result.status_text)
    assert_equal count, entries(project).count
  end

  test 'a stale lock version is refused' do
    sign_in(data.admin)
    result = restore(entry(project, 'updated', budget: 20), _item_lock_version_: project.lock_version - 1)
    assert_equal 409, result.status
    assert_equal 30, project.reload.budget
  end

  test 'validations apply: a name taken since stays taken' do
    project.update!(name: 'Apollo 11')
    Project.create!(name: 'Apollo')
    sign_in(data.admin)
    result = restore(entry(project, 'updated', budget: 20)) # name was Apollo then
    assert_match(/already been taken/, result.body.dig('_message_', 'text'))
    assert_equal 'Apollo 11', project.reload.name
  end

  test 'columns dropped since are ignored; columns added since keep their value' do
    audit = entry(project, 'updated', budget: 20)
    VueScaffold::Audit.unscoped.where(id: audit.id).update_all("data = jsonb_set(data, '{attributes}', (data -> 'attributes') - 'starts_on' || '{\"dropped_column\": 1}')")
    project.update!(starts_on: Date.new(2026, 1, 1))
    sign_in(data.admin)
    assert_equal 200, restore(audit.reload).status
    assert_equal [ 20, Date.new(2026, 1, 1) ], [ project.reload.budget, project.starts_on ]
  end

  test 'only what users edit is restored' do
    member = data.member
    member.update!(name: 'Member Two')
    old_key = member.reload.authorization_cache_key
    VueScaffold::User.where(id: member.id).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP) # code-maintained: not in the form
    sign_in(data.admin)
    assert_equal 200, restore(entry(member, 'created')).status
    assert_equal 'Member', member.reload.name
    assert_operator member.authorization_cache_key, :>, old_key
  end

  test 'members restore versions of records they may update, and only there' do
    task, other = data[:task], data[:other_task]
    task.update!(priority: 5)
    other.update!(priority: 5)
    sign_in(data.member)
    assert_equal 200, restore(entry(task, 'created')).status
    assert_equal 1, task.reload.priority
    assert_includes [ 403, 404 ], restore(entry(other, 'created')).status
    assert_equal 5, other.reload.priority
    assert_includes [ 403, 404 ], restore(entry(project, 'updated', budget: 20)).status # read only on the project itself
    assert_equal 30, project.reload.budget
  end

  test 'a version that would move a record outside the user\'s rights is refused' do
    moved = Task.create!(project: data[:other_project], name: 'Transfer')
    moved.update!(project: project) # now in Apollo: the member's
    sign_in(data.member)
    assert_includes [ 403, 404 ], restore(entry(moved, 'created')).status # back to Gemini
    assert_equal project.id, moved.reload.project_id
  end

  test 'offered on a record\'s own audit rows, not on the Audits screen' do
    task = data[:task]
    task.update!(priority: 2)
    sign_in(data.member)
    nested = scaffold(:get, '/en/audits', { _nesting_: { parent: 'Task', parent_id: task.id, association: 'audits' } })
    offered = items(nested).to_h { |row| [ VueScaffold::Audit.unscoped.find(row['id']).event, row.dig('_actions_', 'restore') ] }
    assert_equal({ 'created' => true, 'updated' => false }, offered) # the update is the record as it is now
    top = scaffold(:get, '/en/audits')
    assert_not items(top).any? { |row| row.dig('_actions_', 'restore') }
  end

  test 'left out of the menu where it does not apply: security events, the current version' do
    assert_equal true, VueScaffold::Audit.vs_normalized_config.dig('actions', 'restore', 'hidden') # the menu skips it when disabled
    sign_in(data.admin)
    login = VueScaffold::Audit.unscoped.where(item_type: 'VueScaffold::User', item_id: data.admin.id, event: 'security').first
    assert login, 'signing in records a security event'
    menu = { constraints: [] } # as the list's row flags ask
    assert_not VueScaffold::Audit.restore_authorized_for?(data.admin, login, menu)
    assert_not VueScaffold::Audit.restore_authorized_for?(data.admin, entries(project).where(event: 'updated').last, menu) # same as now
    assert VueScaffold::Audit.restore_authorized_for?(data.admin, entry(project, 'updated', budget: 20), menu)
    assert_match(/already as in this version/, restore(entries(project).where(event: 'updated').last).status_text) # called anyway: said so
  end

  # --- the preview the confirm dialog shows ---

  def preview(audit, record = audit.item) = restore(audit, record, _preview_: true).body['_preview_']

  test 'the preview lists what would change, and changes nothing' do
    sign_in(data.admin)
    count = entries(project).count
    shown = preview(entry(project, 'updated', budget: 20))
    assert_equal 2, shown['changes']                     # budget and description
    assert_equal project.lock_version, shown['lock_version']
    assert_match(%r{<td>Budget</td><td>30</td><td><strong>20</strong></td>}, shown['text'])
    assert_match(%r{<td>Description</td><td>Third</td><td><strong>—</strong></td>}, shown['text'])
    assert_equal [ 30, count ], [ project.reload.budget, entries(project).count ]
  end

  test 'the preview shows booleans as words and times for the browser to localize' do
    project.update!(active: false)
    sign_in(data.admin)
    text = preview(entry(project, 'created'))['text']
    assert_match(%r{<td>Active</td><td>No</td><td><strong>Yes</strong></td>}, text)
    assert_match(%r{Back to the version created <time datetime="\d{4}-\d\d-\d\dT[\d:]+Z">}, text)
  end

  test 'the preview names records, not keys, and escapes values' do
    task = data[:task]
    task.update!(project: data[:other_project], name: '<b>Launch</b>')
    sign_in(data.admin)
    text = preview(entry(task, 'created'))['text']
    assert_match(%r{<td>Project</td><td>Gemini</td><td><strong>Apollo</strong></td>}, text)
    assert_includes text, '&lt;b&gt;Launch&lt;/b&gt;'
  end

  test 'the preview says when nothing would change, or when it could not be saved' do
    sign_in(data.admin)
    assert_equal 0, preview(entries(project).where(event: 'updated').last)['changes']
    project.update!(name: 'Apollo 11')
    Project.create!(name: 'Apollo')
    assert_match(/cannot be saved.*already been taken/, preview(entry(project, 'updated', budget: 20))['text'])
  end

  test 'the preview is refused where the restore would be' do
    data[:other_task].update!(priority: 5)
    sign_in(data.member)
    assert_includes [ 403, 404 ], restore(entry(data[:other_task], 'created'), _preview_: true).status
  end

  test 'confirming applies what the preview showed; an edit in between is a conflict' do
    sign_in(data.admin)
    audit = entry(project, 'updated', budget: 20)
    seen = preview(audit)['lock_version']
    project.update!(budget: 31) # someone else, meanwhile
    assert_equal 409, restore(audit, _item_lock_version_: seen).status
    assert_equal 31, project.reload.budget
    assert_equal 200, restore(audit, _item_lock_version_: preview(audit)['lock_version']).status
    assert_equal 20, project.reload.budget
  end

  # --- secrets: set through the form, never restored ---

  test 'the edit form sets a password; the trail and restores leave it alone' do
    member = data.member
    sign_in(data.admin)
    result = scaffold(:put, "/en/users/#{member.id}", { password: 'Changed-pass-9', password_confirmation: 'Changed-pass-9', lock_version: member.lock_version })
    assert_equal 200, result.status, result.body.inspect
    digest = member.reload.password_digest
    assert member.authenticate('Changed-pass-9')
    changed = entries(member).last
    assert_equal [ VueScaffold::Auditable::SECRET ] * 2, changed.data['changes']['password_digest']
    assert_not changed.data['attributes'].key?('password_digest')
    assert_not_includes changed.data.to_json, 'Changed-pass-9'
    member.update!(name: 'Renamed')
    assert_equal 200, restore(entry(member, 'created')).status
    assert_equal [ 'Member', digest ], [ member.reload.name, member.password_digest ] # the name goes back, the password stays
  end

  test 'the restore is recorded with who did it and from where, and listed so' do
    post '/en/sessions', params: { login: 'admin', password: GemData::PASSWORD }, as: :json, env: { 'REMOTE_ADDR' => '192.0.2.7' }
    restore(entry(project, 'updated', budget: 20))
    restored = entries(project).last
    assert_equal [ 'restored', 'admin', '192.0.2.7' ], [ restored.event, restored.operator, restored.ip_address ]
    row = items(scaffold(:get, '/en/audits', { _nesting_: { parent: 'Project', parent_id: project.id, association: 'audits' } })).find { |r| r['id'] == restored.id }
    assert_equal [ 'admin', '192.0.2.7' ], [ row.dig('operator', 'value'), row.dig('location', 'value') ] # not "System" and blank
  end
end
