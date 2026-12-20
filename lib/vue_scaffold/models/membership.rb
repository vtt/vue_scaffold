# Platform model: the behaviour of VueScaffold::Membership
# (app/models/vue_scaffold/membership.rb includes it).
module VueScaffold::Models::Membership
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    belongs_to :user, inverse_of: :memberships

    delegate :login, to: :user

    delegate :name, to: :user

    delegate :email, to: :user

    belongs_to :group, inverse_of: :memberships

    validates :user, :group, presence: true

    validates :user, uniqueness: { scope: :group, message: 'already has that group' }
    # nobody is a member of the built-in Anonymous group (everyone holds its grants)
    validate { errors.add(:group, I18n.t('security.errors.anonymous_group')) if group_id == VueScaffold::Models::Group::ANONYMOUS_ID }
    before_save { throw :abort if group_id == VueScaffold::Models::Group::ANONYMOUS_ID } # (a save that skips validation, an import)

    after_commit :update_user_and_authorization_cache_key

  end

  class_methods do
    # Applied from another node (replication, §9.8): what the change means to
    # open pages here (the authorization caches follow the replicated
    # authorization_cache_key by themselves).
    def vs_on_replicated(_changes) = VueScaffold::Live.everyone_permissions_changed

    # The roles `user` may give in the group: any for a site admin or a group
    # admin of it (or a group above), member or manager for its managers, none
    # otherwise. Without a group: what the user may give in some group.
    def assignable_roles(user, group_id)
      return [] unless user.is_a?(VueScaffold::User)
      user = user.simulated_user if user.simulated_user
      return ROLES.keys if user.admin?
      if group_id.nil?
        return ROLES.keys if user.administered_group_ids.any?
        return [ MEMBER, MANAGER ] if user.managing_group_ids.any?
        return []
      end
      return ROLES.keys if user.administered_group_ids(true).include?(group_id)
      return [ MEMBER, MANAGER ] if user.managing_group_ids(true).include?(group_id)
      []
    end

    def authorized_query(user, permission = 'read', options = {})
      return self.none unless user.is_a?(VueScaffold::User)
      return self.none unless user.enabled
      user = user.simulated_user if user.simulated_user
      return self.unscoped if user.admin?
      return self.none if user.immutable
      case permission.to_s
      when 'create', 'recover', 'recycle', 'expunge'
        # group managers and admins create/recover/recycle/expunge memberships (checked per record)
        user.managing_group_ids.count > 0 ? self.unscoped : self.none
      when 'read'
        # cannot read memberships of immutable users
        # operator can read all memberships within managing role group scopes
        # operator can read active memberships within group scopes
        # (users by a subquery, never a join: another join of users, e.g. a sort's count, would rename it)
        self.unscoped.where(user_id: VueScaffold::User.unscoped.where(immutable: false).select(:id))
            .where('memberships.group_id IN (?) OR (memberships.enabled = true AND memberships.group_id IN (?))', user.managing_group_ids(true), user.group_ids(true))
      when 'update', 'delete'
        # operator cannot update/delete memberships of admin users
        # operator cannot update/delete memberships of immutable users
        # group managers and admins update/delete memberships in their groups and subgroups;
        # admin memberships only where the operator is a group admin
        if user.managing_group_ids.count > 0
          self.unscoped.where(user_id: VueScaffold::User.unscoped.where(immutable: false, admin: false).select(:id), group_id: user.managing_group_ids(true))
              .where('memberships.role < ? OR memberships.group_id IN (?)', ADMIN, user.administered_group_ids(true).presence || [ nil ])
        else
          # operator can delete own active memberships
          permission.to_s == 'delete' ? self.unscoped.where(enabled: true, user_id: user.id) : self.none
        end
      else
        self.none
      end
    end

    # managers see deleted memberships of the groups they manage, except
    # those of immutable users (which they never see)
    def recycle_scope(user, audits, permission = 'recycle')
      user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
      return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
      return audits if user.admin?
      return audits.none if user.immutable
      audits.where("(audits.data -> 'attributes' ->> 'group_id') IN (?)", user.managing_group_ids(true).map(&:to_s).presence || [ '' ])
            .where("(audits.data -> 'attributes' ->> 'user_id') NOT IN (SELECT CAST(id AS text) FROM #{VueScaffold::User.quoted_table_name} WHERE immutable = true)")
    end

    def recycle_recover_callback(ids = [])
      user_ids = VueScaffold::Membership.unscoped.where(id: ids, enabled: true).pluck(:user_id)
      VueScaffold::User.unscoped.where(id: user_ids).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP)
      VueScaffold::Live.permissions_changed(user_ids)
    end

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.authorized_query(user)
      query = query.joins(:group, :user).reorder(Arel.sql("CONCAT(users.name, ' (', groups.name, ')'), memberships.id")) # (by the label shown, a to z)
      query = query.where("CONCAT(users.name, ' (', groups.name, ')') ILIKE ?", "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, Arel.sql("CONCAT(users.name, ' (', groups.name, ')')"))
    end

    def create_authorized_for?(user, nesting_parent_record = nil, options = {})
      return false unless user.is_a?(VueScaffold::User) # (a visitor: never)
      return true if user.admin?
      return user.managing_group_ids(true).include?(nesting_parent_record.id) if nesting_parent_record.is_a?(VueScaffold::Group)
      super
    end

    def vs_config
      {
        menu: { name: 'security.memberships', parent: 'security', i18n: 'activerecord.models.membership,2', label: 'Memberships', icon: 'fa-user-check', order: 300 },
        create: {
          columns: [ :group, :user, :role, :enabled ]
        },
        list: {
          columns: [ :group, :user, :role, :enabled ]
        },
        show: {
          columns: [ :id, :group, :user, :role, :enabled ]
        },
        columns: {
          role: {
            css_class: 'vs-center',
            description: :'security.texts.role_scope', # what managers and admins can do
            form_ui: :select,
            options: {
              select: VueScaffold::Membership::ROLES
            },
            search_ui: :select
          },
          group: { search_sql: 'groups.name', sort_sql: 'groups.name' },
          user: { search_sql: 'users.name || users.login', sort_sql: 'users.name' },
        },
        search: {
          text: [ :group, :user ],
        }
      }
    end
  end

  # member: belongs to the group; manager: also manages the memberships of the
  # group and its subgroups (adding existing or new users); admin: also
  # creates subgroups, grants their permissions, and manages users.
  MEMBER = 0
  MANAGER = 1
  ADMIN = 2
  ROLES = { MEMBER => :'security.roles.member', MANAGER => :'security.roles.manager', ADMIN => :'security.roles.admin' }.freeze

  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User)
    user = user.simulated_user if user.simulated_user # (simulating: what that user may)
    return false unless user.enabled
    return true if user.admin?
    return false if user.immutable
    case permission.to_s
    when 'create'
      # operator cannot create memberships of admin user and immutable user
      return false if self.user.try(:admin) || self.user.try(:immutable)
      # operator cannot create invalid memberships
      return false unless self.valid?
      # operator cannot create membership that is already persisted
      return false if self.persisted?
      # operator cannot create membership unless in one of their groups, with a role they may give
      return false unless user.managing_group_ids(true).include?(self.group_id)
      return false unless VueScaffold::Membership.assignable_roles(user, self.group_id).include?(self.role.to_i)
      return true
    when 'recover'
      # as creating it, read live: a membership of a group subtree being
      # recovered is back in the database, in groups recovered with it
      return false if self.user.try(:admin) || self.user.try(:immutable)
      return false unless self.valid?
      return false unless user.role_over_group?(self.group_id, MANAGER)
      return false if self.role.to_i >= ADMIN && !user.role_over_group?(self.group_id, ADMIN)
      return true
    when 'recycle'
      # managers: deleted memberships of their groups, never immutable users'
      return false if self.user.try(:immutable)
      return user.managing_group_ids(true).include?(self.group_id)
    when 'read'
      # as the list shows them (authorized_query): never immutable users';
      # managers, those of the groups they manage; members, the active ones
      # of their groups
      return false if self.user.try(:immutable)
      return true unless self.persisted?
      return self.class.authorized_query(user, 'read').exists?(id: self.id)
    when 'update', 'delete', 'expunge'
      # operator cannot update/delete/expunge memberships of admin users & immutable users
      return false if self.user.try(:admin) || self.user.try(:immutable)
      # operator cannot update/delete/expunge memberships unless in one of their groups (before
      # and after a move), with roles they may give (before and after a change): managers
      # leave admin memberships alone
      groups = [ self.group_id, (self.group_id_in_database if self.persisted?) ].compact.uniq
      return false unless groups.all? { |g| user.managing_group_ids(true).include?(g) }
      roles = [ self.role.to_i, (self.role_in_database.to_i if self.persisted?) ].compact.uniq
      return false unless groups.all? { |g| (roles - VueScaffold::Membership.assignable_roles(user, g)).empty? }
      return true
    else
      return false
    end
  end

  def to_label
    "#{self.group.try(:name)} : #{self.user.try(:login)}"
  end

  private

  # Changes the authorization cache key of the user (and of the one it was
  # taken from, when the membership changed hands) so cached permissions are
  # rebuilt (update_all: update_columns is guarded by lock_version since
  # Rails 7.1 and silently skips stale objects).
  def update_user_and_authorization_cache_key
    user_ids = [ user_id, *previous_changes['user_id'] ].compact.uniq
    return unless VueScaffold::User.unscoped.where(id: user_ids).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP) > 0
    VueScaffold::Live.permissions_changed(user_ids)
  end

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def membership_group_form_column(record, config)
      options = config[:options] || {}
      query = VueScaffold::Group.unscoped.where.not(id: VueScaffold::Models::Group::ANONYMOUS_ID) # (nobody joins Anonymous)
      query = query.where(id: @user.managing_group_ids(true)) unless @user.try(:admin)
      # the roles offered depend on the group
      { 'ui' => 'select', 'options' => options.merge({ 'column' => 'group_id', 'dependencies' => [ 'role' ], 'select' => query.reorder(:created_at, :id).pluck(:id, :name).to_h }), 'value' => record.try(:group_id) }
    end

    # the roles the operator may give in the group (managers: member or manager)
    def membership_role_form_column(record, config)
      options = config[:options] || {}
      roles = VueScaffold::Membership.assignable_roles(@user, record.try(:group_id))
      { 'ui' => 'select', 'options' => options.merge({ 'select' => VueScaffold::Membership::ROLES.slice(*roles).transform_values { |v| I18n.t(v) } }), 'value' => record.try(:role) }
    end
  end
end
