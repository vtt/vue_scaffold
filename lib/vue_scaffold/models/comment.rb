# Platform model: the behaviour of VueScaffold::Comment
# (app/models/vue_scaffold/comment.rb includes it).
module VueScaffold::Models::Comment
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable

  included do
    scaffold :private, :auditing, :commenting

    belongs_to :user, inverse_of: :comments, optional: true # none: a visitor who is not signed in (public models)

    belongs_to :commentable, polymorphic: true

    validates :commentable, presence: true
    validates :user, presence: true, on: :create, unless: :by_visitor? # a visitor's note has no author (where the Anonymous group may comment); one whose author was deleted keeps none

    # the author: whoever is signed in (the user an admin simulates, when simulating)
    before_validation(on: :create) do
      current = Thread.current[:current_user]
      self.user ||= current.try(:simulated_user) || current
    end

  end

  class_methods do
    # Notes the user may read (instance authorized_for? has the full rules):
    # on a permissible model's records those they may read and hold
    # "comment" on; on the gem's users, groups, memberships and permissions
    # those they may read; and every reply below those, at any depth.
    # Visitors the same, by the Anonymous group's grants. Update: their own
    # among them, and the anonymous ones (no author: instance authorized_for?
    # wants "update" on the record).
    def authorized_query(user, permission = 'read', options = {})
      user = VueScaffold.principal(user)
      return self.none unless VueScaffold.principal?(user)
      user = user.simulated_user if user.simulated_user
      return self.none unless user.enabled
      return self.unscoped if user.admin?
      VueScaffold.cache_fetch('authorized_query', self.name, user.authorization_cache_key, permission) do
        options[:descendants] ||= []
        options[:descendants] << self.name
        threads = self.unscoped.none
        commentable_models.each do |klass| # (replies: reached from their thread below)
          next if options[:descendants].include?(klass.polymorphic_name)
          roots = readable_roots_sql(klass, user, options)
          # attribute key: a 'comments.' hash key makes Rails alias joined admin.comments and breaks merges
          threads = threads.or(self.unscoped.where(commentable_type: klass.polymorphic_name).where(roots)) if roots
        end
        next threads if VueScaffold.denied_query?(threads) && user.is_a?(VueScaffold::Anonymous) # (a visitor with none: recognizably so, no Comments menu; signed in: an empty list)
        notes = with_replies(threads)
        next notes unless permission.to_s == 'update'
        own = user.id ? notes.where(user_id: user.id) : notes.none # (a visitor is nobody's author: never user_id nil = nil)
        own.or(notes.where(user_id: nil))
      end
    end

    # The models notes go on (Commentable; the notes themselves: replies,
    # apart), from the code: never a scan of every note for their types
    def commentable_models
      ActiveRecord::Base.descendants.filter_map do |model|
        next if model.abstract_class? || model.name.nil? || !model.include?(VueScaffold::Commentable) || model.polymorphic_name == self.polymorphic_name
        klass = model.polymorphic_name.safe_constantize
        klass if klass && (model.name.safe_constantize.equal?(model)) && (klass.table_exists? rescue false) # (a class reloaded away, or one whose table is gone: none)
      end.uniq
    end

    # SQL on comments.commentable_id (or `column`): the records of `klass`
    # whose notes the user reads (nil: none). within: of those records alone
    # (their ids: a page's, the rest never worked out). text: the column a
    # text one (a deleted note's, in its audit), the ids compared as text.
    def readable_roots_sql(klass, user, options = {}, column: 'comments.commentable_id', within: nil, text: false)
      return nil unless klass.respond_to?(:authorized_query) && klass.include?(VueScaffold::Commentable) && !VueScaffold.unruled_model?(klass) # (the record rule's notes_taken?)
      conditions = [ 'read' ]
      conditions << 'comment' if VueScaffold.comment_permission(klass) == 'comment' # a permissible model: notes need "comment"
      parts = conditions.map do |permission|
        query = klass.authorized_query(user, permission, options)
        return nil if VueScaffold.denied_query?(query)
        query = query.where(klass.primary_key => within) if within
        "#{column} IN (#{ids_sql(klass, query, text)})"
      end
      parts.join(' AND ')
    end

    # the notes on these records of `klass` the user reads (the Notes count
    # of a list's page, or of a record shown: records the user reads):
    # theirs alone worked out, never every note readable. The replies to
    # notes listed: all of them (a reply is read as its note is)
    def readable_on(klass, ids, user)
      user = VueScaffold.principal(user)
      return none unless VueScaffold.principal?(user)
      user = user.simulated_user if user.simulated_user
      return none unless user.enabled
      notes = unscoped.where(commentable_type: klass.polymorphic_name, commentable_id: ids)
      return notes if user.admin?
      return notes if klass.polymorphic_name == polymorphic_name
      roots = readable_roots_sql(klass, user, within: ids)
      roots ? notes.where(roots) : none
    end

    # Deleted notes in the recycle bin: those the user may still recycle,
    # recover or expunge (or, 'read', read: the audit trail), by the same
    # rules as a live note (instance authorized_for?), in SQL: its record's
    # notes readable (a reply: its note, still there, readable), and to
    # delete, its author, or whoever may delete the record its thread is on,
    # or a thread on their own user record
    def recycle_scope(user, audits, permission = 'recycle')
      return audits if VueScaffold.admin_user?(user)
      user = VueScaffold.principal(user)
      return audits.none unless VueScaffold.principal?(user) && user.enabled
      effective = user.simulated_user || user
      return audits if effective.admin?
      attribute = ->(column) { "(audits.data -> 'attributes' ->> #{connection.quote(column)})" }
      type, id = attribute.('commentable_type'), attribute.('commentable_id')
      on = ->(klass, sql) { "(#{type} = #{connection.quote(klass.polymorphic_name)} AND #{sql})" }
      reply_of = ->(notes) { VueScaffold.denied_query?(notes) ? nil : on.(self, "#{id} IN (#{ids_sql(self, notes, true)})") }
      models = commentable_models
      readable = models.filter_map { |klass| (sql = readable_roots_sql(klass, user, column: id, text: true)) && on.(klass, sql) }
      readable << reply_of.(authorized_query(user, 'read'))
      readable.compact!
      return audits.none if readable.empty?
      audits = audits.where(readable.join(' OR '))
      return audits if permission.to_s == 'read'
      allowed = []
      allowed << "#{attribute.('user_id')} = #{connection.quote(effective.id.to_s)}" if effective.id # (its author; a visitor: nobody's)
      deletable = unscoped.none
      models.each do |klass|
        records = klass.respond_to?(:authorized_query) ? klass.authorized_query(user, 'delete') : nil
        next if records.nil? || VueScaffold.denied_query?(records)
        allowed << on.(klass, "#{id} IN (#{ids_sql(klass, records, true)})")
        deletable = deletable.or(unscoped.where(commentable_type: klass.polymorphic_name).where("comments.commentable_id IN (#{ids_sql(klass, records, false)})"))
      end
      if effective.id
        own = VueScaffold::User.polymorphic_name
        allowed << "(#{type} = #{connection.quote(own)} AND #{id} = #{connection.quote(effective.id.to_s)})" # (on their own user record)
        deletable = deletable.or(unscoped.where(commentable_type: own, commentable_id: effective.id))
      end
      allowed << reply_of.(with_replies(deletable)) unless VueScaffold.denied_query?(deletable)
      allowed.compact!
      allowed.empty? ? audits.none : audits.where(allowed.join(' OR '))
    end

    # the ids of a query of `klass`'s records, as SQL (as text: to compare
    # with an audit's)
    def ids_sql(klass, query, text)
      key = "#{klass.quoted_table_name}.#{klass.connection.quote_column_name(klass.primary_key)}"
      query.unscope(:order, :select, :includes, :preload, :eager_load).select(Arel.sql(text ? "CAST(#{key} AS text)" : key)).to_sql
    end

    # A visitor fills in a note's text and what it is about (never its
    # author); the record decides where (the Anonymous group's grants).
    def authorized_column_for?(user, permission = 'read', col)
      return col.to_s != 'user_id' if user.nil?
      super
    end

    # the notes and the replies below them, all the way down (live: a new
    # reply is seen at once)
    def with_replies(threads)
      self.unscoped.where(<<~SQL.squish)
        comments.id IN (WITH RECURSIVE thread(id) AS (#{threads.select(:id).to_sql}
          UNION SELECT reply.id FROM #{quoted_table_name} reply JOIN thread ON reply.commentable_type = #{connection.quote(self.name)} AND reply.commentable_id = thread.id)
          SELECT id FROM thread)
      SQL
    end

    # Adding a note needs the "comment" permission on the record it goes on,
    # so New is offered in a record's notes (a nested list), not on the
    # Comments screen itself; the record is checked when the note is saved.
    def create_authorized_for?(user, record = nil, options = {})
      parent = options[:nesting_parent]
      return false unless parent
      parent.respond_to?(:authorized_for?) ? parent.authorized_for?(user, VueScaffold.comment_permission(parent.class)) : true # (visitors: the Anonymous group's)
    end

    # Authors edit their own notes, nobody else's; they delete them, and so
    # does whoever may change or delete the record at the top of the thread
    # (instance authorized_for?).
    # (a visitor: the record decides, by the Anonymous group's grants)
    def update_authorized_for?(user, record = nil, options = {})
      record ? record.authorized_for?(user, 'update', options) : VueScaffold.principal(user).enabled
    end

    def delete_authorized_for?(user, record = nil, options = {})
      record ? record.authorized_for?(user, 'delete', options) : VueScaffold.principal(user).enabled
    end

    def authorized_for?(user, permission = 'read', options = {})
      return !VueScaffold.denied_query?(authorized_query(user, permission)) if permission.to_s == 'read'
      return super unless permission.to_s == 'create'
      user = VueScaffold.principal(user) # (a visitor: where the Anonymous group may comment)
      user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
      VueScaffold.principal?(user) && user.enabled # the record decides (instance authorized_for?): its comment permission
    end

    def nested_comment_ids(ids)
      nested_ids = VueScaffold::Comment.where(commentable_type: 'VueScaffold::Comment', commentable_id: ids).pluck(:id)
      return nested_ids if nested_ids.count == 0
      nested_ids += nested_comment_ids(nested_ids)
    end

    # Visitors read notes anonymously: no author (nor, as on every model, who
    # last changed it; the addresses are in the audit trail, hidden too)
    def vs_visitor_hidden_columns = super + %w[user]

    def vs_config
      {
        menu: { name: 'maintenance.comments', parent: 'maintenance', i18n: 'activerecord.models.comment,2', label: 'Comments', icon: 'fa-comments', order: 200 },
        list: {
          columns: [ :user, :commentable, :text ]
        },
        show: {
          columns: [ :id, :user, :commentable, :text ]
        },
        create: { columns: [ :commentable, :text ] },
        update: { columns: [ :text ] },
        columns: {
          user: { sort_sql: 'users.login '},
          text: { form_ui: :text, css_class: 'vs-wrap' }
        }
      }
    end
  end

  # Who may do what with a note (a reply: by the record at the top of its
  # thread); site admins anything:
  #
  #             permissible model         users, groups, memberships,
  #                                       permissions
  #   read      read it + "comment"       read it
  #   create    "comment"                 update it
  #   update    author + "comment";       author
  #             an anonymous note (no
  #             author): "comment" + update it
  #   delete    "comment" + (author or    author, or delete it, or
  #             delete it)                your own user record
  #
  # (recycle, recover, expunge: as delete.) Visitors the same, by the
  # Anonymous group's grants; a visitor is nobody's author.
  NOTE_PERMISSIONS = %w[read create comment update delete recycle recover expunge].freeze

  def authorized_for?(user, permission = 'read', options = {})
    permission = permission.to_s
    return super unless NOTE_PERMISSIONS.include?(permission)
    user = VueScaffold.principal(user)
    return false unless VueScaffold.principal?(user) && user.enabled
    effective = user.simulated_user || user
    return true if effective.admin?
    root = thread_root
    return false unless root
    author = effective.id.present? && user_id.present? && user_id == effective.id # (a visitor: nobody's)
    case permission
    when 'read' then notes_readable?(user, root)
    when 'create' then notes_addable?(user, root) && (!commentable.is_a?(VueScaffold::Comment) || commentable.authorized_for?(user, 'read'))
    when 'comment' then notes_addable?(user, root) && notes_readable?(user, root) # a reply to this note
    when 'update' # its author; an anonymous note, whoever may comment on and update the record
      notes_readable?(user, root) && (author || (user_id_in_database.nil? && notes_addable?(user, root) && root.respond_to?(:authorized_for?) && root.authorized_for?(user, 'update')))
    else notes_readable?(user, root) && (author || deletable?(user, root) || (root.is_a?(VueScaffold::User) && root.id == effective.id))
    end
  end

  # The record a thread of notes is about (not a note).
  def thread_root
    node = commentable
    100.times { break unless node.is_a?(VueScaffold::Comment); node = node.commentable } # depth guard
    node
  end

  def to_label
    self.text.try(:truncate, 30)
  end

  # written by a visitor (nobody signed in): no author
  def by_visitor? = VueScaffold::RequestContext.active? && Thread.current[:current_user].nil?

  private

  # a model without rules (scaffold :private, nothing defined): admins only
  # (and a record whose model takes no notes, or has no rules: nobody's)
  def notes_readable?(user, root)
    return false unless notes_taken?(root)
    readable = root.authorized_for?(user, 'read')
    VueScaffold.comment_permission(root.class) == 'comment' ? readable && root.authorized_for?(user, 'comment') : readable
  end

  def notes_addable?(user, root)
    return false unless notes_taken?(root)
    root.authorized_for?(user, VueScaffold.comment_permission(root.class))
  end

  def notes_taken?(root) = root.class.include?(VueScaffold::Commentable) && !VueScaffold.unruled_model?(root.class) && root.respond_to?(:authorized_for?)

  def deletable?(user, root) = root.respond_to?(:authorized_for?) && root.authorized_for?(user, 'delete')

  # List/show column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    # The author is part of a note: whoever signed in may read the note sees
    # who wrote it (visitors: never an author, vs_visitor_hidden_columns); the
    # link follows the user's own rules. No author: a deleted user's name,
    # struck through (kept on the note as they went: data['author']), or a
    # visitor's note (Anonymous).
    def comment_user_column(record, config)
      author = record.user
      return { 'style' => nil, 'value' => author.to_label, 'id' => author.id, 'link' => author.authorized_for?(@user) } if author
      gone = record.data.is_a?(Hash) && record.data['author'].is_a?(Hash) ? record.data['author']['name'].presence || record.data['author']['login'] : nil
      if gone
        title = I18n.t('security.texts.deleted_author', default: 'Deleted user')
        return { 'style' => nil, 'value' => gone, 'sort_value' => gone, 'link' => false, 'html' => %(<s title="#{ERB::Util.h(title)}">#{ERB::Util.h(gone)}</s>) }
      end
      { 'style' => nil, 'value' => I18n.t('security.texts.anonymous', default: 'Anonymous'), 'link' => false }
    end
  end
end
