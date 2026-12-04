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
    validates :user, presence: true, unless: :open_thread? # a visitor may note records of public models

    # the author: whoever is signed in (the user an admin simulates, when simulating)
    before_validation(on: :create) do
      current = Thread.current[:current_user]
      self.user ||= current.try(:simulated_user) || current
    end

  end

  class_methods do
    # Notes the user may read (instance authorized_for? has the full rules):
    # the notes of public models' records; on a permissible model's records
    # those they may read and hold "comment" on; on the gem's users, groups,
    # memberships and permissions those they may read; and every reply below
    # those, at any depth. Update: their own among them (only authors edit).
    def authorized_query(user, permission = 'read', options = {})
      user = user.simulated_user if user.is_a?(VueScaffold::User) && user.simulated_user
      unless user.is_a?(VueScaffold::User) && user.enabled # a visitor: notes on public models (none: no Comments menu)
        threads = open_threads
        return VueScaffold.denied_query?(threads) ? threads : with_replies(threads)
      end
      return self.unscoped if user.admin?
      VueScaffold.cache_fetch('authorized_query', self.name, user.authorization_cache_key, permission) do
        options[:descendants] ||= []
        options[:descendants] << self.name
        threads = open_threads
        self.unscoped.distinct.pluck(:commentable_type).each do |commentable_type|
          next if commentable_type == self.name # replies: reached from their thread below
          klass = commentable_type.safe_constantize
          next if klass.nil? || VueScaffold.public_model?(klass) || options[:descendants].include?(commentable_type) # (public: in open_threads)
          roots = readable_roots_sql(klass, user, options)
          # attribute key: a 'comments.' hash key makes Rails alias joined admin.comments and breaks merges
          threads = threads.or(self.unscoped.where(commentable_type: commentable_type).where(roots)) if roots
        end
        notes = with_replies(threads)
        permission.to_s == 'update' ? notes.where(user_id: user.id) : notes
      end
    end

    # SQL on comments.commentable_id: the records of `klass` whose notes the
    # user reads (nil: none)
    def readable_roots_sql(klass, user, options = {})
      return nil unless klass.respond_to?(:authorized_query)
      key = klass.primary_key
      conditions = [ 'read' ]
      conditions << 'comment' if VueScaffold.comment_permission(klass) == 'comment' # a permissible model: notes need "comment"
      parts = conditions.map do |permission|
        query = klass.authorized_query(user, permission, options)
        return nil if VueScaffold.denied_query?(query)
        "comments.commentable_id IN (#{query.unscope(:order).select(key).to_sql})"
      end
      parts.join(' AND ')
    end

    # Deleted notes in the recycle bin: those the user may still delete (the
    # same rules: instance authorized_for? with recycle, recover, expunge)
    def recycle_scope(user, audits, permission = 'recycle')
      return audits if VueScaffold.admin_user?(user)
      ids = audits.to_a.select { |audit| new((audit.data['attributes'] || {}).slice(*column_names)).authorized_for?(user, permission) }.map(&:id)
      audits.where(id: ids)
    end

    # A visitor fills in a note's text and what it is about (never its
    # author); the record decides where (public models only).
    def authorized_column_for?(user, permission = 'read', col)
      return col.to_s != 'user_id' if user.nil?
      super
    end

    # the notes on records of public models (everyone's)
    def open_threads
      types = VueScaffold::Paths.registry.values.select { |m| m.include?(VueScaffold::Commentable) && VueScaffold.public_model?(m) }.map(&:name)
      types.empty? ? self.unscoped.none : self.unscoped.where(commentable_type: types)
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
      parent.respond_to?(:authorized_for?) ? parent.authorized_for?(user, VueScaffold.comment_permission(parent.class)) : true # a public record: anyone, signed in or not
    end

    # Authors edit their own notes, nobody else's; they delete them, and so
    # does whoever may change or delete the record at the top of the thread
    # (instance authorized_for?).
    # (a visitor: the record decides, public models only)
    def update_authorized_for?(user, record = nil, options = {})
      record ? record.authorized_for?(user, 'update', options) : user.nil? || (user.is_a?(VueScaffold::User) && user.enabled)
    end

    def delete_authorized_for?(user, record = nil, options = {})
      record ? record.authorized_for?(user, 'delete', options) : user.nil? || (user.is_a?(VueScaffold::User) && user.enabled)
    end

    def authorized_for?(user, permission = 'read', options = {})
      return !VueScaffold.denied_query?(authorized_query(user, permission)) if user.nil? && permission.to_s == 'read' # a visitor: notes on public models
      return super unless permission.to_s == 'create'
      return true if user.nil? # a visitor: only on public models (the record decides)
      user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
      user.is_a?(VueScaffold::User) && user.enabled # the record decides (instance authorized_for?): its comment permission
    end

    def nested_comment_ids(ids)
      nested_ids = VueScaffold::Comment.where(commentable_type: 'VueScaffold::Comment', commentable_id: ids).pluck(:id)
      return nested_ids if nested_ids.count == 0
      nested_ids += nested_comment_ids(nested_ids)
    end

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
  #             permissible model         users, groups, memberships,   public model
  #                                       permissions
  #   read      read it + "comment"       read it                        everyone
  #   create    "comment"                 update it                      everyone
  #   update    author + "comment"        author                         author
  #   delete    "comment" + (author or    author, or delete it, or       author
  #             delete it)                your own user record
  #
  # (recycle, recover, expunge: as delete; on public models site admins only)
  NOTE_PERMISSIONS = %w[read create comment update delete recycle recover expunge].freeze

  def authorized_for?(user, permission = 'read', options = {})
    permission = permission.to_s
    return super unless NOTE_PERMISSIONS.include?(permission)
    effective = user.is_a?(VueScaffold::User) ? (user.simulated_user || user) : nil
    return true if effective && user.enabled && effective.admin?
    root = thread_root
    return false unless root
    author = effective.present? && user_id.present? && user_id == effective.id
    if VueScaffold.public_model?(root.class) # everyone reads and adds; authors edit and delete theirs; the bin: site admins only
      return author if %w[update delete].include?(permission)
      return %w[read create comment].include?(permission)
    end
    return false unless effective && user.enabled
    case permission
    when 'read' then notes_readable?(user, root)
    when 'create' then notes_addable?(user, root) && (!commentable.is_a?(VueScaffold::Comment) || commentable.authorized_for?(user, 'read'))
    when 'comment' then notes_addable?(user, root) && notes_readable?(user, root) # a reply to this note
    when 'update' then author && notes_readable?(user, root)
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

  # a note (or reply) about a record of a public model
  def open_thread?
    root = thread_root
    root.present? && VueScaffold.public_model?(root.class)
  end

  private

  # a model without rules (scaffold :private, nothing defined): admins only
  def notes_readable?(user, root)
    return false if VueScaffold.unruled_model?(root.class)
    return true unless root.respond_to?(:authorized_for?)
    readable = root.authorized_for?(user, 'read')
    VueScaffold.comment_permission(root.class) == 'comment' ? readable && root.authorized_for?(user, 'comment') : readable
  end

  def notes_addable?(user, root)
    return false if VueScaffold.unruled_model?(root.class)
    return true unless root.respond_to?(:authorized_for?)
    root.authorized_for?(user, VueScaffold.comment_permission(root.class))
  end

  def deletable?(user, root) = root.respond_to?(:authorized_for?) && root.authorized_for?(user, 'delete')

  # List/show column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    # The author is part of a note: whoever may read the note sees who wrote
    # it (a visitor's note: no author); the link follows the user's own rules.
    def comment_user_column(record, config)
      author = record.user
      { 'style' => nil, 'value' => author&.to_label, 'id' => author&.id, 'link' => author&.authorized_for?(@user) }
    end
  end
end
