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
    # Notes the user may read (or update, delete: same rules with that
    # permission): their own, the notes on records they hold the permission
    # for, and every reply below those, at any depth (comments on comments).
    def authorized_query(user, permission = 'read', options = {})
      user = user.simulated_user if user.is_a?(VueScaffold::User) && user.simulated_user
      return with_replies(open_threads) unless user.is_a?(VueScaffold::User) && user.enabled # a visitor: notes on public models
      return self.unscoped if user.admin?
      VueScaffold.cache_fetch('authorized_query', self.name, user.authorization_cache_key, permission) do
        options[:descendants] ||= []
        options[:descendants] << self.name
        threads = self.unscoped.where(user_id: user.id).or(open_threads)
        self.unscoped.distinct.pluck(:commentable_type).each do |commentable_type|
          next if commentable_type == self.name # replies: reached from their thread below
          commentable_class = commentable_type.safe_constantize
          if commentable_class.respond_to?(:authorized_query) && !options[:descendants].include?(commentable_type)
            sub_query = commentable_class.authorized_query(user, permission, options)
            next if VueScaffold.denied_query?(sub_query)
            # attribute key: a 'comments.' hash key makes Rails alias joined admin.comments and breaks merges
            threads = threads.or(self.unscoped.where(commentable_type: commentable_type).where("comments.commentable_id IN (#{sub_query.select(:id).to_sql})"))
          end
        end
        with_replies(threads)
      end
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

  # Adding a note, or a reply to one at any depth ("comment" on a note):
  # the "comment" permission on the record at the top of the thread.
  # Changing it: its author only (nobody rewrites what someone else wrote).
  # Deleting it: its author, or whoever may change or delete that record
  # (a user removes notes about themselves; a record's editors, those on it).
  def authorized_for?(user, permission = 'read', options = {})
    permission = permission.to_s
    return true if open_thread? # a record of a public model: everyone, signed in or not
    return super unless %w[create comment update delete].include?(permission)
    return false unless user.is_a?(VueScaffold::User) && user.enabled
    effective = user.simulated_user || user
    return true if effective.admin?
    author = persisted? && user_id == effective.id
    case permission
    when 'create'
      may_comment_on?(user, commentable)
    when 'comment'
      may_comment_on?(user, self) && authorized_for?(user, 'read')
    when 'update'
      author
    else # delete
      author || may_change_root?(user)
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

  # whether the user may change or delete the record at the top of the thread
  def may_change_root?(user)
    root = thread_root
    return false unless root.respond_to?(:authorized_for?)
    root.authorized_for?(user, 'update') || root.authorized_for?(user, 'delete')
  end

  def may_comment_on?(user, target)
    root = target.is_a?(VueScaffold::Comment) ? target.thread_root : target
    root.respond_to?(:authorized_for?) ? root.authorized_for?(user, VueScaffold.comment_permission(root.class)) : root.present?
  end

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
