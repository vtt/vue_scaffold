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

    # a join request grants nothing until it is approved
    validate :enabled_only_when_approved

    after_commit :update_user_and_authorization_cache_key

  end

  class_methods do
    # Join requests `user` may approve or reject: pending, in the groups they
    # manage (the group's own managers and admins, and those of the groups
    # above it, as for every membership).
    def pending_requests_for(user)
      return none unless user.is_a?(VueScaffold::User)
      authorized_query(user, 'update').where(status: PENDING)
    end

    # Approve or reject: a pending request the user may update (hidden on
    # every other row).
    def approve_authorized_for?(user, record = nil, options = {})
      return false unless user.is_a?(VueScaffold::User)
      return user.admin? || user.managing_group_ids.any? unless record
      record.status == PENDING && record.authorized_for?(user, 'update')
    end

    def reject_authorized_for?(user, record = nil, options = {}) = approve_authorized_for?(user, record, options)

    # Emails a new request to the group's own managers and admins (those of
    # the groups above it see it under "Pending group requests" when they
    # sign in).
    def notify_request(membership)
      recipients = VueScaffold::User.unscoped.where(enabled: true, immutable: false)
                                    .where(id: unscoped.where(group_id: membership.group_id, enabled: true).where('role >= ?', MANAGER).select(:user_id))
      recipients.each do |recipient|
        VueScaffold::SecurityMailer.group_join_request(membership, recipient.email, I18n.locale.to_s).deliver_later
      end
    end

    # Emails the requester the decision.
    def notify_decision(membership)
      VueScaffold::SecurityMailer.group_join_decision(membership, I18n.locale.to_s).deliver_later
    end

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
        self.unscoped.joins(:user).where("users.immutable = false AND (group_id in (?) OR (memberships.enabled = true AND group_id in (?)))", user.managing_group_ids(true), user.group_ids(true))
      when 'update', 'delete'
        # operator cannot update/delete memberships of admin users
        # operator cannot update/delete memberships of immutable users
        # group managers and admins update/delete memberships in their groups and subgroups;
        # admin memberships only where the operator is a group admin
        if user.managing_group_ids.count > 0
          self.unscoped.joins(:user).where('users.immutable': false, 'users.admin': false, group_id: user.managing_group_ids(true))
              .where('memberships.role < ? OR memberships.group_id IN (?)', ADMIN, user.administered_group_ids(true).presence || [ nil ])
        else
          # operator can delete own active memberships
          permission.to_s == 'delete' ? self.unscoped.where(enabled: true, user_id: user.id) : self.none
        end
      else
        self.none
      end
    end

    # managers see deleted memberships of the groups they manage
    def recycle_scope(user, audits, permission = 'recycle')
      user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
      return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
      return audits if user.admin?
      audits.where("(audits.data -> 'attributes' ->> 'group_id') IN (?)", user.managing_group_ids(true).map(&:to_s).presence || [ '' ])
    end

    def recycle_recover_callback(ids = [])
      user_ids = VueScaffold::Membership.unscoped.where(id: ids, enabled: true).pluck(:user_id)
      VueScaffold::User.unscoped.where(id: user_ids).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP)
      VueScaffold::Live.permissions_changed(user_ids)
    end

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.authorized_query(user)
      query = query.joins(:group, :user).reorder('groups.name, users.name')
      query = query.where("CONCAT(users.name, ' (', groups.name, ')') ILIKE ?", "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, Arel.sql("CONCAT(users.name, ' (', groups.name, ')')"))
    end

    def create_authorized_for?(user, nesting_parent_record = nil, options = {})
      return true if user.admin?
      return user.managing_group_ids(true).include?(nesting_parent_record.id) if nesting_parent_record.is_a?(VueScaffold::Group)
      super
    end

    def vs_config
      {
        menu: { name: 'security.memberships', parent: 'security', i18n: 'activerecord.models.membership,2', label: 'Memberships', icon: 'fa-user-check', order: 300 },
        actions: {
          # join requests: hidden on rows that aren't pending requests the user may decide
          approve: { icon: 'fa-check', label: :'security.actions.approve', confirm: true, hidden: true, method: 'POST', order: 1, type: 'member' },
          reject: { icon: 'fa-ban', label: :'security.actions.reject', confirm: true, hidden: true, method: 'POST', order: 2, type: 'member' }
        },
        create: {
          columns: [ :group, :user, :role, :enabled ]
        },
        list: {
          columns: [ :group, :user, :role, :status, :enabled ]
        },
        show: {
          columns: [ :id, :group, :user, :role, :status, :enabled ]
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
          status: {
            css_class: 'vs-center',
            form_ui: :select,
            options: {
              select: { NORMAL => :normal, PENDING => :pending, REJECTED => :rejected }
            },
            search_ui: :select
          },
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

  # A membership is normal, or a join request: pending until a manager of the
  # group decides, rejected after (kept, so the user cannot ask again).
  NORMAL = 0
  PENDING = 1
  REJECTED = 2

  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User)
    return false unless user.enabled
    return true if user.admin?
    return false if user.immutable
    case permission.to_s
    when 'create', 'recover'
      # operator cannot create/recover memberships of admin user and immutable user
      return false if self.user.try(:admin) || self.user.try(:immutable)
      # operator cannot create/recover invalid memberships
      return false unless self.valid?
      # operator cannot create/recover membership that is already persisted
      return false if self.persisted?
      # operator cannot create/recover membership unless in one of their groups, with a role they may give
      return false unless user.managing_group_ids(true).include?(self.group_id)
      return false unless VueScaffold::Membership.assignable_roles(user, self.group_id).include?(self.role.to_i)
      return true
    when 'read', 'recycle'
      # operator cannot read/recycle memberships of immutable users
      return false if self.user.try(:immutable)
      # operator with group manging role can read/recycle memberships of all other users
      return true if user.managing_group_ids.count > 0
      # operator can read memberships belong to same group scopes
      return true if user.group_ids(true).include?(self.group_id)
      return false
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

  def enabled_only_when_approved
    return if status.to_i == NORMAL || !enabled
    errors.add(:enabled, I18n.t('security.errors.request_not_approved'))
  end

  # Records the user's groups and changes their authorization cache key so
  # cached permissions are rebuilt. Reads a fresh row (the association may hold
  # a stale object) and uses update_all: update_columns is guarded by
  # lock_version since Rails 7.1 and silently skips stale objects.
  def update_user_and_authorization_cache_key
    user = VueScaffold::User.unscoped.find_by(id: user_id)
    return unless user
    data = user.data
    data['groups'] = user.groups.ids
    VueScaffold::User.unscoped.where(id: user.id).update_all([ "data = ?, #{VueScaffold::AUTHORIZATION_CACHE_BUMP}", data.to_json ])
    VueScaffold::Live.permissions_changed(user.id)
  end

  # Custom scaffold actions (run inside VueScaffold::Handler): deciding join
  # requests (made with Group's "Request to join").
  module ScaffoldActions
    def action_approve = decide_request(VueScaffold::Membership::NORMAL)
    def action_reject = decide_request(VueScaffold::Membership::REJECTED)

    private

    # approve: the membership is enabled (access at once); reject: it stays,
    # so the user cannot ask again. The requester is told by email.
    def decide_request(status)
      return halt(:not_found) unless @record
      return unauthorized unless @record.status == VueScaffold::Membership::PENDING && @record.authorized_for?(@user, 'update')
      @record.update!(status: status, enabled: status == VueScaffold::Membership::NORMAL)
      VueScaffold::Membership.notify_decision(@record)
      @status = I18n.t(status == VueScaffold::Membership::NORMAL ? 'security.status.approved' : 'security.status.rejected', user: @record.user.to_label, group: @record.group.name)
      @json['_id_'] = @record.id
      @json['item'] = get_list_column_values(@record).merge('_actions_' => member_actions_for(@record), '_lock_version_' => @record.lock_version, '_label_' => @record.to_label)
      respond(@json, :ok)
    end
  end

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def membership_group_form_column(record, config)
      options = config[:options] || {}
      query = VueScaffold::Group.unscoped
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
