# Platform model: the behaviour of VueScaffold::User
# (app/models/vue_scaffold/user.rb includes it).
module VueScaffold::Models::User
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  LAZY_COLUMNS = %w[picture].freeze

  included do
    scaffold :private, :auditing, :commenting

    has_secure_password validations: false

    # A disabled user is logged out of every open socket at once.
    after_update_commit { VueScaffold::Cable.disconnect_user(self) if saved_change_to_enabled? && !enabled }

    # A new password signs the user out elsewhere: changed by the user, every
    # other session ends (this one stays); by anyone else (an admin, a
    # manager, a job), every session.
    after_update_commit :end_sessions_after_password_change, if: :saved_change_to_password_digest?
    # a new email (where resets go): the address it had is told, whoever changed it
    after_update_commit :email_change_notice, if: -> { saved_change_to_email? && saved_change_to_email.first.present? }

    attr_accessor :simulated_user

    # set by the profile's own command once the current password (or a
    # recent sign-in) checked out: the only way a user's own password changes
    attr_accessor :own_password_confirmed

    has_many :my_audits, class_name: 'VueScaffold::Audit', inverse_of: :user

    # deleted: their comments stay (and other people's replies under them),
    # their name kept on each (shown struck through), before the link goes
    before_destroy(prepend: true) do
      VueScaffold::Comment.unscoped.where(user_id: id).update_all(
        [ "data = data || jsonb_build_object('author', jsonb_build_object('name', ?::text, 'login', ?::text))", name, login ]
      )
    end
    has_many :comments, inverse_of: :user, dependent: :nullify

    has_many :memberships, inverse_of: :user, dependent: :destroy

    # single sign-on accounts linked to the user (one per provider)
    has_many :identities, class_name: 'VueScaffold::Identity', inverse_of: :user, dependent: :destroy
    # devices the user stays signed in on (they go with a change that should sign them out)
    has_many :trusted_devices, class_name: 'VueScaffold::TrustedDevice', inverse_of: :user, dependent: :delete_all
    has_many :passkeys, class_name: 'VueScaffold::Passkey', inverse_of: :user, dependent: :delete_all
    after_update_commit :revoke_trusted_devices, if: :trusted_devices_lost?

    has_many :groups, through: :memberships, inverse_of: :users

    # the grants the user holds: enabled ones, of enabled groups, through
    # enabled memberships (a membership is unique per group: each grant once)
    has_many :permissions, -> { where(enabled: true).where('groups.enabled': true, 'memberships.enabled': true) }, through: :groups

    validates :login, presence: true, uniqueness: true
    validates :email, presence: true # (not unique: a contact address; the login identifies the user)

    validates :name, presence: true, allow_blank: false

    validates :password, confirmation: true, allow_blank: true

    # an immutable user (a service account) is never a site admin
    validate { errors.add(:admin, I18n.t('security.errors.immutable_admin')) if admin && immutable }
    validate :keep_a_site_admin
    validate :password_policy
    before_destroy { throw(:abort) if last_site_admin? }
    # (on every save, also those that skip validations: an import, a restore)
    before_save :keep_own_fixed, if: :persisted?
    before_save { keep_a_site_admin; throw(:abort) if errors.any? }

    validates_format_of :email, with: /\A[^@\s]+@([^@\s]+\.)+[^@\s]+\z/

    after_initialize :set_defaults

    before_validation :check_user

    self.audit_config = { ignore_columns: 'data' }

  end

  # a user without any membership (enabled or not)
  NO_MEMBERSHIPS_SQL = 'NOT EXISTS (SELECT 1 FROM admin.memberships m WHERE m.user_id = users.id)'.freeze

  class_methods do
    # The signed-in user as each request and socket command loads them: all
    # but the picture (megabytes, served by its own URL; read on demand)
    def signed_in = select(column_names - LAZY_COLUMNS)
    def current
      Thread.current[:current_user]
    end

    # Users of the operator's groups whose memberships the operator covers:
    # a member of a group the operator manages, and every manager membership
    # of theirs in a group the operator manages, every admin membership in a
    # group the operator administers. So a manager edits no group admin, and
    # nobody takes over (by a password reset) rights they do not hold.
    def editable_members_sql(user)
      none = [ '00000000-0000-0000-0000-000000000000' ] # matches no group (IN (NULL) would be unknown, not false)
      managing = user.managing_group_ids(true).presence || none
      administered = user.administered_group_ids(true).presence || none
      sanitize_sql_array([ <<~SQL.squish, managing, VueScaffold::Membership::MANAGER, VueScaffold::Membership::ADMIN, administered, VueScaffold::Membership::MANAGER, managing ])
        EXISTS (SELECT 1 FROM admin.memberships m WHERE m.user_id = users.id AND m.enabled = true AND m.group_id IN (?))
        AND NOT EXISTS (SELECT 1 FROM admin.memberships m WHERE m.user_id = users.id AND m.role >= ?
          AND NOT ((m.role >= ? AND m.group_id IN (?)) OR (m.role = ? AND m.group_id IN (?))))
      SQL
    end

    def authorized_query(user, permission = 'read', options = {})
      return self.none unless user.is_a?(VueScaffold::User)
      return self.none unless user.enabled
      user = user.simulated_user if user.simulated_user
      return self.unscoped.where.not(id: user.id) if user.admin? && permission.to_s == 'delete'
      return self.unscoped if user.admin?
      return self.none if user.immutable
      managing = user.managing_group_ids.count > 0
      case permission.to_s
      when 'create'
        # group managers and admins create users (never site admins or immutable users: the fields are site admins')
        managing ? self.unscoped : self.none
      when 'recycle', 'recover'
        # group managers and admins see deleted users (but immutable ones:
        # recycle_scope) and recover them (never site admins or immutable
        # users: per record); expunging is site admins' only
        managing ? self.unscoped : self.none
      when 'read'
        # cannot read immutable users
        # group managers and admins can read all users (to add them to their groups)
        # others can read active users within group scope
        # everyone reads their own record (in no group too: the list shows it)
        scope = managing ? self.unscoped.where(immutable: false) : self.unscoped.where(enabled: true, immutable: false).where("id in (select user_id from admin.memberships where enabled = true and group_id in (?))", user.group_ids(true))
        scope.or(self.unscoped.where(id: user.id))
      when 'update'
        # everyone updates their own record; group managers and admins also
        # update users in no group and the users of their groups they cover
        # (editable_members_sql), never site admins or immutable users
        own = self.unscoped.where(id: user.id)
        managing ? self.unscoped.where(admin: false, immutable: false).where("(#{editable_members_sql(user)}) OR #{NO_MEMBERSHIPS_SQL}").or(own) : own
      when 'delete'
        # group managers and admins delete users in no group (never
        # themselves, site admins or immutable users)
        managing ? self.unscoped.where(admin: false, immutable: false).where(NO_MEMBERSHIPS_SQL).where.not(id: user.id) : self.none
      else
        self.none
      end
    end

    # a column left out by `signed_in`: loaded when read (one query), never an
  # error on a record loaded without it
  LAZY_COLUMNS.each do |column|
    define_method(column) do
      return super() if has_attribute?(column)
      @lazy_columns ||= {}
      @lazy_columns.fetch(column) { @lazy_columns[column] = self.class.unscoped.where(id: id).pick(column) }
    end
  end

  def reload(*)
    @lazy_columns = nil
    super
  end

  def authorized_for?(user, permission = 'read', options = {})
      return false unless user.is_a?(VueScaffold::User)
      return false unless user.enabled
      user = user.simulated_user if user.simulated_user
      return true if user.admin?
      return false if user.immutable
      !VueScaffold.denied_query?(self.authorized_query(user, permission))
    end

    def authorized_column_for?(user, permission = 'read', col)
      return false unless user.is_a?(VueScaffold::User)
      return false unless user.enabled
      user = user.simulated_user if user.simulated_user
      return true if user.admin?
      return false if user.immutable
      return false if ['admin', 'immutable'].include?(col.to_s)
      true
    end

    # The recycle bin's count of a column its deleted entries can't count
    # (Handler::Recycling#recycle_counts): a deleted user's grants are those
    # its enabled memberships (deleted with it) reach in groups still there
    # and enabled, as the user would hold them back; those `viewer` may read.
    # { deleted entry id => count }, or nil (not a column counted here).
    def recycle_count(column, audit_ids, viewer)
      return nil unless column.to_s == 'permissions'
      memberships = VueScaffold::Audit.unscoped.where(event: 'deleted', item_type: 'VueScaffold::Membership', parent_id: audit_ids)
                                    .where("audits.data -> 'attributes' ->> 'enabled' = 'true'")
                                    .pluck(:parent_id, Arel.sql("audits.data -> 'attributes' ->> 'group_id'"))
      groups = VueScaffold::Group.unscoped.where(id: memberships.map(&:last).uniq, enabled: true).pluck(:id).map(&:to_s)
      grants = VueScaffold::Permission.authorized_query(viewer).unscope(:order).where(group_id: groups, enabled: true).group(:group_id).count
      memberships.each_with_object(Hash.new(0)) { |(audit_id, group_id), counts| counts[audit_id] += grants[group_id] || grants[group_id.to_s] || 0 }
    end

    # Deleted users: group managers and admins see them all but immutable
    # users (site admins' only).
    def recycle_scope(user, audits, permission = 'recycle')
      user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
      return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
      return audits if user.admin?
      return audits.none if user.immutable || permission.to_s == 'expunge' || user.managing_group_ids.count == 0
      audits.where("COALESCE(audits.data -> 'attributes' ->> 'immutable', 'false') <> 'true'")
    end

    # A recovered user comes back in no group: its memberships deleted with
    # it stay in the memberships' recycle bin (VueScaffold::Handler::Recycling).
    def recycle_recover_detached = [ 'VueScaffold::Membership' ]

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.authorized_query(user)
      query = query.reorder(:name)
      query = query.where('name ILIKE ?', "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, :name)
    end

    def api_token_authorized_for?(user, record = nil, options = {})
      return false if !user.try(:admin?) && (record.is_a?(VueScaffold::User) && record.id != user.try(:id))
      true
    end

    # The person's own profile: signed-in users but immutable ones (visitors:
    # the login dialog, from the 401)
    def profile_authorized_for?(user, record = nil, options = {})
      user.is_a?(VueScaffold::User) && user.enabled && !user.immutable
    end

    # Choosing a language: any signed-in user, for themselves.
    def language_authorized_for?(user, record = nil, options = {})
      user.is_a?(VueScaffold::User) && user.enabled
    end

    # Disconnecting one of a user's single sign-on accounts (params identity):
    # the user themselves, from the profile; the account's own rule decides
    # (never their last way in). Site admins use the Sign-in methods list.
    def sso_unlink_authorized_for?(user, record = nil, options = {})
      user = VueScaffold.principal(user)
      user.is_a?(VueScaffold::User) && user.enabled && (record.nil? || record.id == (user.simulated_user || user).id)
    end

    # Removing one of a user's passkeys (params passkey): the user themselves,
    # from the profile (never while simulating). Site admins use Security ›
    # Passkeys.
    def passkey_remove_authorized_for?(user, record = nil, options = {})
      user = VueScaffold.principal(user)
      user.is_a?(VueScaffold::User) && user.enabled && !user.simulated_user && (record.nil? || record.id == user.id)
    end

    # Choosing a color theme: any signed-in user, for themselves.
    def theme_authorized_for?(user, record = nil, options = {})
      user.is_a?(VueScaffold::User) && user.enabled
    end

    # The user a site admin simulates (the session's simulated_user_id), or
    # nil: only while the person signed in is still a site admin, and the
    # user one they may still simulate (enabled, neither admin nor immutable).
    def simulation_target(current_user, id)
      return nil unless current_user.is_a?(VueScaffold::User) && current_user.admin && current_user.enabled && id.present?
      unscoped.find_by(id: id.to_s, enabled: true, admin: false, immutable: false)
    end

    def simulate_authorized_for?(user, record = nil, options = {})
      return false if record.try(:id) == user.try(:id)
      return false if record && (!record.enabled || record.admin || record.immutable)
      user.try(:admin?)
    end

    def vs_config
      {
        secrets: [ :password_digest, :tokens ], # tokens: API, password reset, one-time password
        menu: { name: 'security.users', parent: 'security', i18n: 'activerecord.models.user,2', label: 'Users', icon: 'fa-users', order: 200 },
        actions: {
          'api_token': { icon: 'fa-key', hidden: true, confirm: true, confirm_text: :'security.texts.reset_api_token_warning', label: :'security.actions.reset_api_token', order: 1000, type: 'member' },
          'simulate': { icon: 'fa-user-ninja', label: :'security.actions.simulate', order: 9999, member: true, type: 'security' },
          # the navbar's own: the person's profile, language and color theme
          'profile': { menu: false }, 'language': { menu: false }, 'theme': { menu: false },
          # the profile's: disconnecting one of the user's single sign-on accounts
          'sso_unlink': { menu: false, type: 'member' },
          # ... and removing one of their passkeys
          'passkey_remove': { menu: false, type: 'member' }
        },
        batch: {
          columns: [ 'enabled' ]
        },
        create: {
          # admin and immutable: shown to (and taken from) site admins only (authorized_column_for?)
          columns: [ :login, :name, :email, :picture, :password, :password_confirmation, :admin, :immutable, :enabled, :force_password_change ],
          groups: [
            { label: :'scaffold.texts.profile', columns: [ :login, :name, :email, :picture, :enabled ] },
            { label: :'scaffold.texts.security', columns: [ :password, :password_confirmation, :force_password_change, :admin, :immutable ] }
         ]
        },
        list: {
          # site admins' logins in blue, immutable users' in red (user_login_column): no columns of their own
          columns: [ :login, :name, :picture, :email, :enabled, :memberships, :permissions, :comments ]
        },
        # Admin and Immutable: no list columns, still searched (Further
        # options; Immutable for site admins only, like the field)
        search: { optional_columns: [ :admin, :immutable ] },
        show: {
          columns: [:id, :login, :name, :picture, :email, :identities, :trusted_devices, :passkeys, :admin, :immutable, :enabled, :force_password_change, :memberships, :permissions, :comments ]
        },
        columns: {
          email: {
            options: { email: true }
          },
          login: { css_class: 'vs-tight '},
          memberships: { count_conditions: { enabled: true } }, # (counted: the enabled ones; the list below shows them all)
          # an avatar or a photo of the user: shown as the picture in the list
          # sorted by having one or not (IS NOT NULL reads no file)
          picture: { sort_sql: "(#{quoted_table_name}.picture IS NOT NULL)",
                     options: { accept: VueScaffold::Attachments::INLINE_TYPES.join(','), max_size: 2.megabytes, image: { width: 40, height: 40 } } },
          immutable: { description: :'security.texts.immutable', options: { dependencies: [ :admin, :force_password_change ] } }, # ticked: Admin and Force password change off (user_admin_form_column, user_force_password_change_form_column)
          password: { form_ui: :password },
          password_confirmation: {
            form_ui: :password,
            options: { match: :password }
          }
        }
      }
    end
  end

  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User)
    return false unless user.enabled
    user = user.simulated_user if user.simulated_user
    # operator cannot delete self
    return false if permission.to_s == 'delete' && user.id == self.id 
    return true if user.admin?
    return false if user.immutable
    case permission.to_s
    when 'create', 'recover'
      # operator cannot create/recover admin user and immutable user
      return false if self.admin || self.immutable
      # operator cannot create/recover invalid user
      return false unless self.valid?
      # operator cannot create/recover user that is already existed
      return false if self.persisted?
      # group managers and admins create and recover users
      return user.managing_group_ids.count > 0
    when 'read', 'recycle'
      # operator cannot read/recycle immutable users
      return false if self.immutable
      # group managers and admins read and recycle all other users
      return true if user.managing_group_ids.count > 0
      return false if permission.to_s == 'recycle'
    when 'update', 'delete'
      # operator cannot delete self
      return false if user.id == self.id && permission.to_s == 'delete'
      # operator cannot update/delete admin users & immutable users
      return false if self.admin || self.immutable
      # operator can update self
      return true if user.id == self.id
      # group managers and admins update users in no group and the users of
      # their groups they cover (editable_members_sql); delete users in no group
      return false unless user.managing_group_ids.count > 0
    else
      # expunge: site admins only
      return false
    end
    # per request: who a manager may edit depends on other users' memberships,
    # which do not change the operator's cache key
    ids = VueScaffold.request_cache('ids', self.class.name, user.authorization_cache_key, permission.to_s) do
      self.class.authorized_query(user, permission, options).ids
    end
    ids.include?(self.id)
  end

  # Columns nobody changes on their own record (login; enabled and
  # immutable: never locking themselves out; force_password_change: for
  # someone else to set), site admins included, by any path (a form, a
  # batch, an import, an audit restore). A site admin may still untick their
  # own Admin. Their own password: on the profile only (own_password_confirmed).
  OWN_FIXED_COLUMNS = %w[login enabled immutable force_password_change].freeze

  def authorized_column_for?(user, permission = 'read', col)
    return false unless user.is_a?(VueScaffold::User)
    return false unless user.enabled
    user = user.simulated_user if user.simulated_user
    return false if permission.to_s == 'update' && persisted? && id == user.id && OWN_FIXED_COLUMNS.include?(col.to_s) # (site admins too)
    return true if user.admin?
    return false if user.immutable
    return false if ['admin', 'immutable'].include?(col.to_s)
    true
  end

  def end_sessions_after_password_change
    acting = Thread.current[:current_user]
    own = acting.is_a?(VueScaffold::User) && acting.id == id
    sessions = ActiveRecord::SessionStore::Session.where("data->>'user_id' = ?", id.to_s)
    current = VueScaffold::Session.current_session_ids
    sessions = sessions.where.not(session_id: current) if own && current.any?
    ids = sessions.pluck(:session_id)
    return if ids.empty?
    VueScaffold::Cable.disconnect_sessions(ids)
    sessions.delete_all
  end

  # (the version of Anonymous's grants too: every user holds them)
  def authorization_cache_key
    self.admin ? "admin/#{self.id}/#{self['authorization_cache_key']}" : "#{self.id}/#{self['authorization_cache_key']}/#{VueScaffold::Group.anonymous_version}" # (each admin their own: their groups, their role)
  end

  # The groups whose grants the user holds: their own (group_ids) and the
  # built-in Anonymous group (what visitors may do, signed-in users may too).
  def grant_group_ids = group_ids | VueScaffold::Group.anonymous_group_ids

  # returns active group ids
  # - when nested = true, it returns all active groups for the user and their nested groups' ids
  def group_ids(nested = false)
    VueScaffold.cache_fetch('group_ids', nested, self.authorization_cache_key) do
      query = nested ? VueScaffold::Group.unscoped.from("(with recursive nested_groups(id) as (select id from admin.groups where enabled = true and id in (select group_id from admin.memberships where enabled = true and user_id = '#{self.id}') UNION select groups.id from nested_groups, admin.groups groups where groups.parent_id = nested_groups.id) select id from nested_groups) as groups") : VueScaffold::Group.unscoped.joins(:memberships).where('groups.enabled': true, 'memberships.enabled': true, 'memberships.user_id': self.id)
      query.pluck(Arel.sql('groups.id')) # the nested query aliases its subquery as groups
    end
  end

  # A site-wide permission (VueScaffold::Permission::SITE_WIDE: dashboard,
  # help): granted to one of the user's groups, with no model. Site admins
  # hold them all; the user an admin simulates decides while simulating.
  def site_permission?(name)
    user = simulated_user || self
    return false unless user.enabled
    return true if user.admin?
    VueScaffold.cache_fetch('site_permission', name.to_s, user.authorization_cache_key) do
      VueScaffold::Permission.unscoped.where(enabled: true, permissible_self: true, name: name.to_s, item_type: nil, group_id: user.grant_group_ids).exists?
    end
  end

  # the highest role of the user's active memberships in active groups
  # (Membership::MEMBER without any): what menus and helps with a role
  # require
  def role
    VueScaffold.cache_fetch('role', self.authorization_cache_key) do
      VueScaffold::Membership.unscoped.joins(:group).where(user_id: self.id, enabled: true, 'groups.enabled': true).maximum(:role).to_i
    end
  end

  # returns active group ids where the user is a manager or a group admin
  # (they manage the group's memberships)
  # - when nested = true, it returns those groups and their nested groups' ids
  def managing_group_ids(nested = false)
    role_group_ids(VueScaffold::Membership::MANAGER, nested)
  end

  # returns active group ids where the user is a group admin (they also
  # create subgroups, grant their permissions, and manage users)
  # - when nested = true, it returns those groups and their nested groups' ids
  def administered_group_ids(nested = false)
    role_group_ids(VueScaffold::Membership::ADMIN, nested)
  end

  # active group ids where the user's membership role is at least `role`
  def role_group_ids(role, nested = false)
    VueScaffold.cache_fetch('role_group_ids', role, nested, self.authorization_cache_key) do
      role = Integer(role)
      query = nested ? VueScaffold::Group.unscoped.from("(with recursive nested_groups(id) as (select id from admin.groups where enabled = true and id in (select group_id from admin.memberships where enabled = true and user_id = '#{self.id}' and role >= #{role}) UNION select groups.id from nested_groups, admin.groups groups where groups.parent_id = nested_groups.id) select id from nested_groups) as groups") : VueScaffold::Group.unscoped.joins(:memberships).where('groups.enabled': true, 'memberships.enabled': true, 'memberships.user_id': self.id).where('memberships.role >= ?', role)
      query.pluck(Arel.sql('groups.id')) # the nested query aliases its subquery as groups
    end
  end

  # returns ids of the groups below the groups the user administers
  # (children at any depth): the groups a group admin may edit and grant
  # permissions to
  # Whether group `group_id` is, or is below, a group where the user's role is
  # at least `role`. Read live, not from the cached lists: groups recovered
  # in the current transaction count (the recycle bin brings back subtrees).
  def role_over_group?(group_id, role)
    return false if group_id.blank?
    (VueScaffold::Group.ancestor_and_self_ids(group_id) & role_group_ids(role)).any?
  end

  def subordinate_group_ids
    VueScaffold.cache_fetch('subordinate_group_ids', self.authorization_cache_key) do
      administered = self.administered_group_ids(true)
      administered.empty? ? [] : VueScaffold::Group.unscoped.where(parent_id: administered).pluck(:id)
    end
  end

  def to_label
    self.name
  end

  # A site admin: enabled, admin (never immutable)
  def site_admin? = !!(admin && enabled && !immutable)

  # Whether it is the only site admin left (the site admins' rows locked
  # till this write commits: two admins demoting each other at once take
  # turns, the second then refused)
  def last_site_admin?
    return false unless persisted? && attribute_in_database('admin') && attribute_in_database('enabled') && !attribute_in_database('immutable')
    others = VueScaffold::User.unscoped.where(admin: true, enabled: true, immutable: false).where.not(id: id)
    VueScaffold::User.unscoped.where(admin: true, enabled: true, immutable: false).order(:id).lock.pluck(:id) if VueScaffold::User.connection.transaction_open?
    !others.exists?
  end

  private

  # Never the last site admin unticked, disabled or made immutable: someone
  # must be left to administer the site
  def keep_a_site_admin
    return if site_admin? || !last_site_admin?
    column = admin ? (enabled ? :immutable : :enabled) : :admin
    errors.add(column, I18n.t('security.errors.last_admin')) unless errors.added?(column, I18n.t('security.errors.last_admin'))
  end

  # The user acting (the one simulated, while simulating) writing their own
  # record: none of OWN_FIXED_COLUMNS changes, nor the password but from
  # the profile. The platform's own writes (a password reset, sign-in
  # counters) aren't the user's.
  def keep_own_fixed
    return if Thread.current[:vs_trusted_write]
    actor = VueScaffold::User.current
    actor = actor.simulated_user || actor if actor.is_a?(VueScaffold::User)
    return unless actor.is_a?(VueScaffold::User) && actor.id == id
    columns = OWN_FIXED_COLUMNS.select { |col| will_save_change_to_attribute?(col) }
    columns << 'password' if will_save_change_to_password_digest? && !own_password_confirmed
    return if columns.empty?
    columns.each { |col| errors.add(col, I18n.t(col == 'password' ? 'security.texts.current_password_profile' : 'security.errors.own_fixed')) }
    throw :abort
  end

  # A new password follows the site's rules (Security.password_error):
  # whoever sets it, site admins included; not the platform's own writes
  # without a user (seeds, the console, jobs). A kiosk (immutable) user's
  # follows none (a shared account, its password the site admins' choice):
  # only never all spaces.
  def password_policy
    return if @password.nil? || @password.empty? || VueScaffold::User.current.nil?
    return errors.add(:password, :blank) if immutable && VueScaffold::Security.blank_password?(@password)
    error = VueScaffold::Security.password_error(@password) unless immutable
    errors.add(:password, error) if error
  end

  def set_defaults
    # any default settings
  end

  def email_change_notice
    VueScaffold::SecurityMailer.email_change_notice(self, saved_change_to_email.first).deliver_later
  end

  def check_user
    self.login.downcase! if self.login
    self.email.downcase! if self.email
    # a kiosk (immutable) user never changes its own password: never forced to;
    # no longer one, its password (set without the rules) is changed at the
    # next sign-in
    self.force_password_change = false if immutable
    self.force_password_change = true if persisted? && will_save_change_to_immutable? && !immutable
    # clear tokens when force_password_change is true
    self.tokens = {} if will_save_change_to_force_password_change? && force_password_change?
  end

  # Form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    # List: a site admin's login in blue, an immutable user's in red (bold,
    # saying why when pointed at), in place of Admin and Immutable columns.
    def user_login_column(record, config)
      if record.try(:immutable)
        title = "#{VueScaffold::User.human_attribute_name(:immutable)}: #{I18n.t('security.texts.immutable')}"
        color = '#e0294d'
      elsif record.try(:admin)
        title = VueScaffold::User.human_attribute_name(:admin)
        color = '#3e8ed0'
      else
        return { style: nil, value: record.login }
      end
      { style: "color: #{color}; font-weight: 600", value: record.login, sort_value: record.login,
        html: %(<span title="#{ERB::Util.h(title)}">#{ERB::Util.h(record.login)}</span>) }
    end

    # Admin, in the forms of site admins: unticked and disabled while the
    # user is immutable (never both); its value still goes with the form.
    def user_admin_form_column(record, config)
      immutable = !!record.try(:immutable)
      { 'ui' => 'checkbox', 'value' => immutable ? false : record.try(:admin),
        'options' => { 'disabled' => immutable, 'submit' => true } }
    end

    # Force password change, likewise: unticked and disabled while the user
    # is immutable (a kiosk user changes no password of its own, nor resets
    # one: only site admins set it)
    def user_force_password_change_form_column(record, config)
      immutable = !!record.try(:immutable)
      { 'ui' => 'checkbox', 'value' => immutable ? false : record.try(:force_password_change),
        'options' => { 'disabled' => immutable, 'submit' => true } }
    end
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    # The user disconnects one of their single sign-on accounts (identity:
    # its id), from the profile: its own rule decides (never their last way
    # in); removing it ends its sessions and emails the user
    def action_sso_unlink
      return halt(:not_found) unless @record
      identity = @record.identities.find_by(id: params['identity'].to_s)
      return halt(:not_found) unless identity
      return unauthorized unless identity.authorized_for?(@user, 'delete')
      identity.destroy!
      VueScaffold::Audit.generate(event: :security, item_type: @model.name, item_id: @record.id, message: 'sso_unlinked', meta: VueScaffold::SSO.audit_meta(identity.provider))
      @status = I18n.t('security.texts.sso_unlinked')
      @json['_message_'] = { css_class: 'is-success', text: I18n.t('security.texts.sso_unlinked') }
      respond(@json, :ok)
    end

    # The profile's single sign-on buttons: Connect for each provider the
    # user has no account of (the user's own step, through the provider: the
    # sign-in pages' flow), Disconnect for each account they may remove
    def sso_profile_buttons(user)
      urls = Rails.application.routes.url_helpers
      linked = user.identities.to_a
      connect = VueScaffold::SSO.providers.filter_map do |key, provider|
        issuer = provider.respond_to?(:issuer) ? provider.issuer.to_s.chomp('/') : nil
        next if linked.any? { |identity| identity.provider == key || (issuer && identity.issuer.to_s.chomp('/') == issuer) }
        query = key == VueScaffold::SSO::DEFAULT_KEY ? {} : { provider: key }
        name = VueScaffold::SSO.name(key)
        # (Confirm it's you first, unless signed in or confirmed in the last
        # 10 minutes; then back to the page it started from)
        { label: ERB::Util.h([ I18n.t('security.actions.sso_link'), name ].compact.join(': ')), href: urls.vue_scaffold_login_sso_path(locale: I18n.locale, link: 1, step: VueScaffold::Authenticator.step_token(session), **query),
          confirm: urls.confirm_sessions_path(locale: I18n.locale), return_here: true, kind: 'sso-connect', icon: VueScaffold::SSO.icon(key) }.compact
      end
      disconnect = linked.select { |identity| identity.authorized_for?(@user, 'delete') }.map do |identity|
        { label: ERB::Util.h("#{I18n.t('security.actions.sso_unlink')}: #{identity.to_label}"), request: true, method: 'PUT', url: @model.vs_member_path('sso_unlink', id: user.id), params: { identity: identity.id },
          kind: 'sso-disconnect', icon: VueScaffold::SSO.icon(identity.provider) }.compact
      end
      connect + disconnect
    end

    # The user removes one of their passkeys (passkey: its id), from the
    # profile: gone (the user told by email, the trail says so: its own callback)
    def action_passkey_remove
      return halt(:not_found) unless @record
      passkey = @record.passkeys.find_by(id: params['passkey'].to_s)
      return halt(:not_found) unless passkey
      VueScaffold.trusted_write { passkey.destroy! } # (the user's own, authorized above: a passkey has no rules of its own to write by)
      @status = I18n.t('security.texts.passkey_removed')
      @json['_message_'] = { css_class: 'is-success', text: I18n.t('security.texts.passkey_removed') }
      respond(@json, :ok)
    end

    # The profile's passkeys: one card each (its device and when it was
    # added), which removes it; then Add a passkey
    def passkey_profile_buttons(user)
      user.passkeys.order(:created_at).map do |passkey|
        { label: ERB::Util.h("#{I18n.t('security.actions.passkey_remove')}: #{passkey.to_label}"), aside: true, request: true, method: 'PUT',
          url: @model.vs_member_path('passkey_remove', id: user.id), params: { passkey: passkey.id }, kind: 'passkey-remove' }
      end + [ passkey_profile_button ]
    end

    # Add a passkey (the profile's): Confirm it's you first, unless signed in
    # or confirmed lately, then the device makes one (VsDialog: passkey)
    def passkey_profile_button
      urls = Rails.application.routes.url_helpers
      # (confirmed through a provider's page: back to the profile, to add it there, not the page it was opened over)
      { label: ERB::Util.h(I18n.t('security.actions.passkey_add')), aside: true, kind: 'passkey-add', confirm: urls.confirm_sessions_path(locale: I18n.locale),
        return_to: @model.vs_collection_path('profile'),
        passkey: { options: urls.passkey_register_options_sessions_path(locale: I18n.locale), register: urls.passkey_register_sessions_path(locale: I18n.locale),
                   added: I18n.t('security.texts.passkey_added'), failed: I18n.t('security.texts.passkey_failed'),
                   unsupported: I18n.t('security.texts.passkey_unsupported') } }
    end

    def action_api_token
      return halt(:not_found) unless @record
      token = SecureRandom.alphanumeric(50)
      @record.tokens['api'] = token
      VueScaffold::Audit.disable { @record.save }
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: @record.id, message: 'reset_api_token')
      @status = I18n.t('security.status.api_token', login: @record.login)
      @json['_message_'] = { css_class: 'is-success', label: I18n.t('security.texts.api_token_title'), text: "<b>#{token}</b>" }
      respond(@json, :ok)
    end

    # The signed-in user picks a color theme (name: one of config.themes;
    # empty: back to the site's). Kept in their preferences, without an audit
    # entry or a new lock version: a display choice, not a change to the user.
    def action_theme
      user = @current_user || @user # the person signed in (@user is the one simulated, if any)
      return halt(:unauthorized) unless user
      name = params['name'].to_s
      return halt(:bad_request) unless name.empty? || VueScaffold.config.themes.include?(name)
      keep_choice(user, 'theme', name)
      @json['_theme_'] = { 'user' => VueScaffold.user_theme(user, session), 'site' => VueScaffold.site_theme }
      respond(@json, :ok)
    end

    # The signed-in user picks a language (code: an available locale), kept
    # in their preferences like the theme: pages without a locale in their
    # path open in it (RequestContext#set_locale).
    def action_language
      user = @current_user || @user # the person signed in (@user is the one simulated, if any)
      return halt(:unauthorized) unless user
      code = params['code'].to_s
      return halt(:bad_request) unless I18n.available_locales.map(&:to_s).include?(code)
      keep_choice(user, 'locale', code)
      respond(@json.merge('_locale_' => code), :ok)
    end

    # (VueScaffold.keep_user_choice: the user's preferences, or the session)
    def keep_choice(user, name, value) = VueScaffold.keep_user_choice(user, name, value, session)

    # The person's own profile: GET shows it, PUT saves it (its own command,
    # never the Users screen's update: the record is always the person's,
    # and the password changes here only, with the current one)
    def action_profile
      return halt(:unauthorized) unless @user # a visitor: the login dialog (the navbar's Sign in)
      # signed in through the navbar's Sign in (retried once signed in): the
      # page they're on, afresh (the dashboard, or the model its address names)
      return respond(@json.merge('_reload_' => true), :ok) if @verb == 'GET' && params['login'].present?
      return halt(:forbidden) if @user.immutable # no access to its own record
      @record = VueScaffold::User.unscoped.find_by(id: @user.id) # (as stored: a socket's user is the one it connected with)
      return halt(:not_found) unless @record
      return profile_save if @verb == 'PUT'
      buttons = [
        { label: I18n.t('scaffold.buttons.update'), method: 'PUT', url: @model.vs_collection_path('profile'), primary: true },
        { label: I18n.t('scaffold.buttons.cancel'), cancel: true }
      ]
      # the single sign-on buttons: a row of their own, above Update and Cancel (never while simulating)
      unless @current_user&.simulated_user
        buttons += sso_profile_buttons(@record).map { |button| button.merge(aside: true) }
        buttons += passkey_profile_buttons(@record) # (each passkey, to remove; Add a passkey: the browser's own ceremony, where it can)
      end
      @json['_dialog_'] = { id: @record.id, buttons: buttons, label: "#{I18n.t('scaffold.actions.update')} (#{@record.name})", components: profile_components(@record),
                            aside_label: VueScaffold::Identity.model_name.human(count: 2) }
      @json['_dialog_']['lock_version'] = @record.lock_version if @record.respond_to?('lock_version')
      respond(@json, :ok)
    end

    # The profile's fields: the update form's (none of OWN_FIXED_COLUMNS),
    # the password fields named as the new one, and the current password
    # asked first (a user without one: none, a recent sign-in instead)
    def profile_components(record)
      components = get_form_components(record, 'update')
      components.each do |component|
        component['label'] = I18n.t('security.texts.new_password') if component['column'] == 'password'
        component['label'] = I18n.t('security.texts.new_password_confirmation') if component['column'] == 'password_confirmation'
      end
      index = components.index { |component| component['column'] == 'password' }
      if index && record.password_digest.present?
        other_way = record.passkeys.exists? || record.identities.any?(&:usable?) # (a passkey or a connected account: confirmed with it instead)
        help = other_way ? 'current_password_forgotten' : (VueScaffold::Security.reset_password_enabled? ? 'current_password_help' : 'current_password_help_admin')
        components.insert(index, { 'column' => 'current_password', 'label' => I18n.t('security.texts.current_password'), 'value' => nil, 'ui' => 'password',
                                   'options' => { 'description' => I18n.t("security.texts.#{help}") }, 'validated' => true })
      end
      components
    end

    # Saves the profile: what the user never changes themselves taken out,
    # and a new password (any text, spaces too) only with the current one (a
    # user without one: after a sign-in or a confirmation in the last 10
    # minutes), so someone at an unlocked screen can't lock them out
    def profile_save
      VueScaffold::User::OWN_FIXED_COLUMNS.each { |col| params.delete(col) }
      params.delete('_batch_')
      if params.key?('password') && params['password'].to_s != ''
        error = own_password_error(params['current_password'].to_s)
        if error
          column = @record.password_digest.present? ? 'current_password' : 'password'
          @json['errors'] = { column => [ error ] }
          # a first password (single sign-on only), or the current one not remembered (left empty):
          # Confirm it's you (a passkey, a provider's sign-in), then the form again
          @json['_confirm_'] = Rails.application.routes.url_helpers.confirm_sessions_path(locale: I18n.locale) if @record.password_digest.blank? || params['current_password'].to_s.empty?
          return respond(@json, :not_acceptable)
        end
        @record.own_password_confirmed = true
      end
      @profile_save = true
      action_update
    end

    # The Users screen's update of one's own record (or a batch of rows with
    # it): the columns one never changes taken out, and no new password
    # (the profile's). The model refuses them on any other path too.
    def action_update
      own = @record && @user.is_a?(VueScaffold::User) && @record.id == (@user.simulated_user || @user).id
      if own && !@profile_save
        VueScaffold::User::OWN_FIXED_COLUMNS.each { |col| params.delete(col) }
        if params.key?('password') && params['password'].to_s != ''
          @json['errors'] = { 'password' => [ I18n.t('security.texts.current_password_profile') ] }
          return respond(@json, :not_acceptable)
        end
      end
      super
    end

    # Why a user's own new password isn't taken, or nil. A wrong current
    # password counts towards the lockout, as at sign-in (no guessing it
    # here instead).
    def own_password_error(current)
      recent = VueScaffold::Authenticator::RECENT_SIGN_IN.to_i
      if @record.password_digest.present?
        return I18n.t('security.texts.confirm_locked') if VueScaffold::Authenticator.locked?(@record)
        if current.empty? # (not remembered: confirmed another way lately, or Confirm it's you first)
          return Time.now.to_i - session[:vs_confirmed_at].to_i <= recent ? nil : I18n.t('security.texts.current_password_or_confirm')
        end
        unless BCrypt::Password.new(@record.password_digest).is_password?(current)
          VueScaffold::Authenticator.count_password_failure(VueScaffold::User.unscoped.find(@record.id))
          return I18n.t('security.texts.current_password_wrong')
        end
      else
        verified = [ session[:signed_in_at], session[:vs_confirmed_at] ].any? { |at| Time.now.to_i - at.to_i <= recent }
        return I18n.t('security.texts.password_reauthenticate') unless verified
      end
      nil
    end

    def action_simulate
      if VueScaffold::User.find_by(id: params[:id].to_s, enabled: true, admin: false, immutable: false)
        session[:simulated_user_id] = params[:id].to_s 
        respond({ '_reload_': true }, :ok)
      else
        halt(:not_found)
      end
    end
  end

  # A change that should sign the user out on every device: a new password,
  # a one-time password turned on or off, disabled, made immutable
  def trusted_devices_lost?
    otp_before, otp_after = (saved_change_to_tokens || [ tokens, tokens ]).map { |t| t.to_h['otp'].to_s }
    saved_change_to_password_digest? || otp_before != otp_after || (saved_change_to_enabled? && !enabled) || (saved_change_to_immutable? && immutable)
  end

  def revoke_trusted_devices = VueScaffold::TrustedDevice.revoke!(id)
end
