require 'test_helper'

# The deleted notes a person may see in the recycle bin (recycle, recover,
# expunge) or in the audit trail (read), worked out in SQL
# (Comment.recycle_scope): the same as a live note's rules decide note by
# note (instance authorized_for?), for every kind of deleted note: on a
# record, a reply to a note still there, a reply whose note is gone too, on
# a record of another team, on the person's own user record, on a record
# below the one granted. And the Notes count of a list's page: the readable
# ones on those rows.
class CommentRecycleScopeTest < ScaffoldTestCase
  PERMISSIONS = %w[read recycle recover expunge].freeze

  setup do
    @apollo, @gemini, @task = data[:project], data[:other_project], data[:task]
    data[:group].permissions.create!(name: 'comment', item: @apollo, permissible_self: true, permissible_descendants: true, enabled: true)
    boss_group = VueScaffold::Group.create!(name: 'Projects: bosses', parent: data[:top], enabled: true)
    %w[read comment delete].each { |name| boss_group.permissions.create!(name: name, item: @apollo, permissible_self: true, permissible_descendants: true, enabled: true) }
    @boss = GemData.user('boss')
    VueScaffold::Membership.create!(user: @boss, group: boss_group, enabled: true)
    @outsider = GemData.user('outsider')
    admin, member = data.admin, data.member
    note = ->(on, by, text) { VueScaffold::Comment.create!(commentable: on, user: by, text: text) }
    kept = note.(@apollo, admin, 'still here')
    gone_parent = note.(@apollo, admin, 'parent, deleted too')
    deleted = [
      data[:comment],                                   # an admin's note on Apollo
      note.(@apollo, member, "the member's own"),
      note.(@gemini, admin, "on Gemini: another team's"),
      note.(kept, admin, 'a reply to a note still there'),
      note.(kept, member, "the member's reply"),
      note.(member, admin, "on the member's own user record"),
      note.(@task, admin, "on Apollo's task (below the grant)")
    ]
    orphan = note.(gone_parent, member, 'a reply whose note is gone too')
    VueScaffold.trusted_write do
      deleted.each(&:destroy!)
      orphan.destroy!
      gone_parent.destroy!
    end
    @audits = VueScaffold::Audit.unscoped.where(item_type: 'VueScaffold::Comment', event: 'deleted')
    assert_equal 9, @audits.count
  end

  # the reference: each deleted note, as it was, asked by the live note's rules
  def one_by_one(user, permission)
    @audits.to_a.select { |audit| VueScaffold::Comment.new((audit.data['attributes'] || {}).slice(*VueScaffold::Comment.column_names)).authorized_for?(user, permission) }.map(&:id).sort
  end

  test "in SQL, the same deleted notes as the live note's rules allow one by one, for everyone, every permission" do
    [ data.member, @boss, @outsider ].each do |user|
      PERMISSIONS.each do |permission|
        assert_equal one_by_one(user, permission), VueScaffold::Comment.recycle_scope(user, @audits, permission).pluck(:id).sort, "#{user.login}: #{permission}"
      end
    end
    assert_operator one_by_one(data.member, 'recycle').size, :>, 0                       # (the cases differ: some allowed)
    assert_operator one_by_one(@boss, 'recycle').size, :>, one_by_one(data.member, 'recycle').size
    assert_equal @audits.count, VueScaffold::Comment.recycle_scope(data.admin, @audits, 'recycle').count
  end

  test 'one query, however many deleted notes' do
    sql = []
    counting = ->(*, payload) { sql << payload[:sql] unless payload[:name] == 'SCHEMA' || payload[:cached] }
    VueScaffold::Comment.recycle_scope(data.member, @audits, 'recycle').to_a # (warm: the rules' cached lookups)
    sql.clear
    ActiveSupport::Notifications.subscribed(counting, 'sql.active_record') { VueScaffold::Comment.recycle_scope(data.member, @audits, 'recycle').to_a }
    assert_operator sql.size, :<=, 2, sql.join("\n")
  end

  test "a list's Notes count: the notes on its rows the person reads" do
    note = VueScaffold::Comment.create!(commentable: @apollo, user: data.admin, text: 'counted')
    VueScaffold::Comment.create!(commentable: note, user: data.admin, text: 'a reply: not a note on the project')
    VueScaffold::Comment.create!(commentable: @gemini, user: data.admin, text: 'not readable by the member')
    counts = ->(user) { VueScaffold::Comment.readable_on(Project, [ @apollo.id, @gemini.id ], user).group(:commentable_id).count }
    assert_equal({ @apollo.id => 2 }, counts.(data.member))                             # (and the one kept in setup)
    assert_equal({ @apollo.id => 2, @gemini.id => 1 }, counts.(data.admin))
    assert_equal({}, counts.(@outsider))
    assert_equal({ note.id => 1 }, VueScaffold::Comment.readable_on(VueScaffold::Comment, [ note.id ], data.member).group(:commentable_id).count) # (replies on a note listed)
  end
end
