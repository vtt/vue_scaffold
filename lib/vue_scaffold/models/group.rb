# Platform model: the behaviour of VueScaffold::Group
# (app/models/vue_scaffold/group.rb includes it).
module VueScaffold::Models::Group
  extend ActiveSupport::Concern

  # The built-in Anonymous group: visitors (nobody signed in) hold its
  # grants, and signed-in users hold them too (VueScaffold::Anonymous,
  # User#group_ids). Site admins manage it like any group, but it can't be
  # deleted or renamed, has no parent or children, and nobody can be its
  # member. Its id is fixed, the same on every site (an admin's export of
  # groups lands on it), and outside the UUIDv7 space the database draws ids
  # from (version digit 0): never one it generates.
  ANONYMOUS_ID = '00000000-0000-0000-0000-000000000001'.freeze
  ANONYMOUS_NAME = 'Anonymous'.freeze
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    belongs_to :parent, class_name: 'VueScaffold::Group', required: false, inverse_of: :children

    has_many :children, class_name: 'VueScaffold::Group', foreign_key: 'parent_id', inverse_of: :parent, dependent: :destroy

    has_many :memberships, inverse_of: :group, dependent: :destroy

    has_many :permissions, inverse_of: :group, dependent: :destroy

    has_many :users, through: :memberships, inverse_of: :groups

    validates :name, uniqueness: true

    validate :parent_outside_own_subtree
    # Anonymous: no parent, no children, its name kept
    validate do
      errors.add(:parent, I18n.t('security.errors.anonymous_group')) if anonymous? && parent_id.present?
      errors.add(:parent, I18n.t('security.errors.anonymous_group')) if parent_id == ANONYMOUS_ID
      errors.add(:name, I18n.t('security.errors.anonymous_group')) if persisted? && anonymous? && will_save_change_to_name?
    end
    # (a save that skips validation, an import: refused the same)
    before_save { throw :abort if (anonymous? && (parent_id.present? || (persisted? && will_save_change_to_name?))) || parent_id == ANONYMOUS_ID }
    before_destroy :keep_anonymous, prepend: true

    # Deleting a group deletes its subtree, memberships and permissions with
    # it (Auditable, without callbacks): note whose access changes first.
    before_destroy :collect_affected_user_ids, prepend: true

    # moved under another parent: what the old parent covered must fit the new one
    before_save(if: -> { persisted? && will_save_change_to_parent_id? }) { @covered_own = VueScaffold::Delegation.covered_permission_ids([ [ id, parent_id_in_database ] ]) }
    after_save(if: -> { @covered_own }) { ids, @covered_own = @covered_own, nil; VueScaffold::Delegation.disable_lost!(ids) }

    # the nested group ids cached for users above it change
    after_commit :update_authorization_cache_keys

  end

  class_methods do
    # Applied from another node (replication, §9.8): what the change means to
    # open pages here (the authorization caches follow the replicated
    # authorization_cache_key by themselves).
    def vs_on_replicated(_changes) = VueScaffold::Live.everyone_permissions_changed

    # Makes the Anonymous group when it isn't there (the first request, a
    # fresh database); a group already named Anonymous stops it, loudly.
    def ensure_anonymous!
      return if VueScaffold::Group.unscoped.exists?(id: ANONYMOUS_ID)
      if VueScaffold::Group.unscoped.exists?(name: ANONYMOUS_NAME)
        raise VueScaffold::ConfigError, "a group is named #{ANONYMOUS_NAME}, the name of the built-in group for visitors: rename it"
      end
      VueScaffold.trusted_write do
        VueScaffold::Group.create!(id: ANONYMOUS_ID, name: ANONYMOUS_NAME, enabled: true, description: 'Visitors (nobody signed in): what this group is granted, they may do; signed-in users too')
      end
    rescue ActiveRecord::RecordNotUnique
      nil # made meanwhile by another process
    end

    # [Anonymous's id] while the group is enabled, else none (read once per request)
    def anonymous_group_ids = anonymous_state[:enabled] ? [ ANONYMOUS_ID ] : []

    # A version of Anonymous and its grants: part of everyone's cache key,
    # so their cached rights are rebuilt when Anonymous changes (its row is
    # touched when one of its permissions does).
    def anonymous_version = anonymous_state[:version]

    def anonymous_state
      VueScaffold.request_cache('anonymous_group') do
        enabled, updated_at = VueScaffold::Group.unscoped.where(id: ANONYMOUS_ID).pick(:enabled, :updated_at)
        { enabled: !!enabled, version: updated_at.to_f }
      end
    end

    # its grants changed (a permission of it): everyone's cached rights are
    # rebuilt, and every open page told
    def anonymous_changed!
      VueScaffold::Group.unscoped.where(id: ANONYMOUS_ID).update_all(updated_at: Time.current)
      Thread.current[:request_cache]&.delete([ 'anonymous_group' ])
      VueScaffold::Live.everyone_permissions_changed
    end

    def authorized_query(user, permission = 'read', options = {})
      return self.none unless user.is_a?(VueScaffold::User)
      return self.none unless user.enabled
      user = user.simulated_user if user.simulated_user
      return self.unscoped if user.admin?
      return self.none if user.immutable
      case permission.to_s
      when 'create'
        # group admins create groups under the groups they administer (checked per record)
        user.administered_group_ids.count > 0 ? self.unscoped : self.none
      when 'update', 'delete'
        # group admins edit and delete the groups below the ones they administer
        ids = user.subordinate_group_ids
        ids.empty? ? self.none : self.unscoped.where(id: ids)
      when 'read'
        self.unscoped.where("groups.id IN (with recursive nested_groups(id) as (select id from admin.groups where enabled = true and id IN (select group_id from admin.memberships where enabled = true and user_id = '#{user.id}') UNION select groups.id from nested_groups, admin.groups groups where groups.parent_id = nested_groups.id) select id from nested_groups)")
      when 'recycle', 'recover', 'expunge'
        # group admins: the deleted groups that were below theirs (recycle_scope, per record)
        user.administered_group_ids.count > 0 ? self.unscoped : self.none
      else
        self.none
      end
    end

    # ids of group `id` and the groups above it (read live)
    def ancestor_and_self_ids(id)
      return [] if id.blank?
      VueScaffold::Group.unscoped.from("(with recursive chain(id, parent_id) as (select id, parent_id from admin.groups where id = #{VueScaffold::Group.connection.quote(id)} UNION select groups.id, groups.parent_id from chain, admin.groups groups where groups.id = chain.parent_id) select id from chain) as groups").pluck(Arel.sql('groups.id'))
    end

    # Recovered groups (inserted without callbacks): the users of the groups
    # above them cache nested group ids that now include them again. (Their
    # memberships and grants, recovered along: those models' own callbacks.)
    def recycle_recover_callback(ids = [])
      group_ids = ids.flat_map { |id| ancestor_and_self_ids(id) }.uniq
      user_ids = VueScaffold::Membership.unscoped.where(group_id: group_ids).distinct.pluck(:user_id)
      return if user_ids.empty?
      VueScaffold::User.unscoped.where(id: user_ids).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP)
      VueScaffold::Live.permissions_changed(user_ids)
    end

    # Group admins see, recover and expunge the deleted groups that were
    # below the groups they administer (as they deleted them).
    def recycle_scope(user, audits, permission = 'recycle')
      user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
      return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
      return audits if user.admin?
      return audits.none if user.immutable
      audits.where("(audits.data -> 'attributes' ->> 'parent_id') IN (?)", user.administered_group_ids(true).map(&:to_s).presence || [ '' ])
    end

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.authorized_query(user)
      query = query.reorder(:name)
      query = query.where('name ILIKE ?', "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, :name)
    end

    # group managers and admins add users to their groups (and subgroups)
    # what a dropdown of groups offers (a group's parent): never Anonymous
    # (no children); the Permissions form offers it (its own list)
    def vs_select_scope(query) = query.where.not(id: ANONYMOUS_ID)

    def add_user_authorized_for?(user, record = nil, options ={})
      return false if record.respond_to?(:anonymous?) && record.anonymous? # (nobody joins Anonymous)
      return false unless user.is_a?(VueScaffold::User)
      return true if user.admin?
      record ? user.managing_group_ids(true).include?(record.id) : user.managing_group_ids.count > 0
    end

    # Lists show top-level groups (those the person may read: a group
    # manager's own at their top), the rest under Children; searching, every level.
    def vs_list_scope(nesting:, params:, user: nil) = vs_tree_roots(nesting: nesting, params: params, user: user)

    def vs_config
      {
        menu: { name: 'security.groups', parent: 'security', i18n: 'activerecord.models.group,2', label: 'Groups', icon: 'fa-user-tag', order: 100 },
        actions: {
          'add_user': { icon: 'fa-user-plus', label: :'security.actions.add_user', type: 'member' }
        },
        batch: { columns: [ :description, :enabled ] },
        create: {
          columns: [ :parent, :name, :description, :enabled ]
        },
        update: {
          columns: [ :parent, :name, :description, :enabled ]
        },
        list: {
          columns: [ :name, :description, :enabled, :children, :permissions, :memberships ]
        },
        show: {
          columns: [ :id, :parent, :name, :description, :enabled, :children, :permissions, :memberships ]
        },
        columns: {
          children: { show_nested_column: true }, # (deeper: a child's children, nested again)
          name: { css_class: 'vs-tight', sort_sql: 'name collate "C"' },
          memberships: { count_conditions: { enabled: true } }, # (counted: the enabled ones; the lists below show them all)
          permissions: { count_conditions: { enabled: true } }
        },
        sorting: { name: :asc }
      }
    end
  end

  # The built-in group visitors are judged by (ANONYMOUS_ID).
  def anonymous? = (id_in_database || id) == ANONYMOUS_ID

  def authorized_for?(user, permission = 'read', options = {})
    return false if anonymous? && %w[delete recycle expunge].include?(permission.to_s) # (site admins either)
    return false unless user.is_a?(VueScaffold::User)
    return false unless user.enabled
    user = user.simulated_user if user.simulated_user
    return true if user.admin?
    return false if user.immutable
    case permission.to_s
    when 'read'
      # as the list shows them (authorized_query)
      !self.persisted? || self.class.authorized_query(user, 'read').exists?(id: self.id)
    when 'create'
      # a child of a group the group admin administers (at any depth)
      !self.persisted? && self.parent_id.present? && user.administered_group_ids(true).include?(self.parent_id)
    when 'update'
      # a group below the administered ones, staying below them
      self.persisted? && user.subordinate_group_ids.include?(self.id) && user.administered_group_ids(true).include?(self.parent_id)
    when 'delete'
      self.persisted? && user.subordinate_group_ids.include?(self.id)
    when 'recycle', 'recover', 'expunge'
      # a deleted group that was below the administered ones (a group of a
      # subtree being recovered: below them again, read live)
      user.role_over_group?(self.parent_id, VueScaffold::Membership::ADMIN)
    else
      false
    end
  end

  # The site-wide permissions (dashboard, help: VueScaffold::Permission::
  # SITE_WIDE), for a group made by code (a language's translators, an
  # app's per-record groups): its members get the dashboard and the help
  # like everyone set up by hand. Those it has already stay as they are.
  #   group.grant_site_permissions!
  def grant_site_permissions!
    VueScaffold::Permission::SITE_WIDE.each do |name|
      VueScaffold::Permission.find_or_create_by!(group_id: id, item_type: nil, item_id: nil, name: name)
    end
  end

  # The "comment" permission on a record (or a whole model: no record) and
  # what is below it, for a group made by code: on a model with permissions,
  # comments need it, reading them included. One it has already stays.
  #   group.grant_comment_permission!(Email::Domain, domain)
  #   group.grant_comment_permission!(Email::Domain)     # every domain
  def grant_comment_permission!(model, record = nil)
    VueScaffold::Permission.find_or_create_by!(group_id: id, item_type: model.to_s, item_id: record&.id, name: 'comment') do |permission|
      permission.permissible_self = true
      permission.permissible_descendants = true
    end
  end

  # ids of this group and the groups above it
  def ancestor_and_self_ids(id = self.id) = self.class.ancestor_and_self_ids(id)

  def nested_groups
    return self.none unless self.persisted?
    VueScaffold::Group.unscoped.where("id in (with recursive nested_groups(id) as (select id from admin.groups where id = '#{self.id}' UNION select groups.id from nested_groups, admin.groups groups where groups.parent_id = nested_groups.id) select id from nested_groups)")
  end

  def to_label
    self.name
  end

  # its name and place stay (site admins either)
  def authorized_column_for?(user, permission = 'read', col)
    return false if anonymous? && permission.to_s == 'update' && %w[name parent parent_id].include?(col.to_s)
    super
  end

  private

  def keep_anonymous
    return unless anonymous?
    errors.add(:base, I18n.t('security.errors.anonymous_group'))
    throw :abort
  end

  def collect_affected_user_ids
    @affected_user_ids = VueScaffold::Membership.unscoped.where(group_id: nested_groups.select(:id)).distinct.pluck(:user_id)
  end

  def parent_outside_own_subtree
    return unless parent_id && persisted? && will_save_change_to_parent_id?
    errors.add(:parent, :invalid) if nested_groups.where(id: parent_id).exists?
  end

  # Users of this group and of the groups above it (before and after a move)
  # cache nested group ids that include it: rebuild them.
  def update_authorization_cache_keys
    ids = ancestor_and_self_ids(id) | ancestor_and_self_ids(parent_id)
    ids |= ancestor_and_self_ids(parent_id_before_last_save) if saved_change_to_parent_id?
    return self.class.anonymous_changed! if anonymous? # (everyone holds its grants)
    user_ids = VueScaffold::Membership.unscoped.where(group_id: ids).distinct.pluck(:user_id) | (@affected_user_ids || [])
    return if user_ids.empty?
    VueScaffold::User.unscoped.where(id: user_ids).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP)
    VueScaffold::Live.permissions_changed(user_ids)
  end

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def group_audits_column(record, config)
      value = @count_maps['audits'][record.id] rescue nil
      { style: nil, value: value || 0, link: @user.try(:admin?) || @user.group_ids(true).include?(record.id) || @user.managing_group_ids(true).include?(record.id) }
    end

    def group_memberships_column(record, config)
      value = @count_maps['memberships'][record.id] rescue nil
      { style: nil, value: value || 0, link: @user.try(:admin?) || @user.group_ids(true).include?(record.id) || @user.managing_group_ids(true).include?(record.id) }
    end

    def group_permissions_column(record, config)
      value = @count_maps['permissions'][record.id] rescue nil
      { style: nil, value: value || 0, link: @user.try(:admin?) || @user.group_ids(true).include?(record.id) || @user.managing_group_ids(true).include?(record.id) }
    end

    def group_name_column(record, config)
      style = 'color: teal' if @user.try(:admin?) || @user.managing_group_ids(true).include?(record.id)
      style = "font-weight: 700; #{style}" if @user.group_ids.include?(record.id)
      { style: style, value: record.name }
    end

    def group_parent_id_form_column(record, config)
      options = config[:options] || {}
      query = VueScaffold::Group.unscoped
      query = query.where.not(id: record.nested_groups.ids) if record.try(:persisted?)
      unless @user.admin?
        query = query.where(id: @user.managing_group_ids(true))
        options[:required] = true
      end
      { 'ui' => 'select', 'options' => options.merge({ 'is_loading' => false, 'select' => query.reorder(:created_at, :id).pluck(:id, :name).to_h }), 'value' => record.try(:parent_id) }
    end
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    def action_add_user
      if @verb == 'POST'
        status = :created
        # managers give the member or manager role; refused before anything is created
        return unauthorized if params['role'].present? && !VueScaffold::Membership.assignable_roles(@user, @record.id).include?(params['role'].to_i)
        if params['user_id']
          user = VueScaffold::User.find_by(id: params['user_id'])
          return unauthorized unless user.try(:authorized_for?, @user)
          new_membership = VueScaffold::Membership.new(group_id: @record.id, user_id: user.id)
          if params['role'].present?
            new_membership.role = params['role'].to_i
          end
          # the membership rules (never a site admin or an immutable user, in their groups, a role they may give)
          return unauthorized unless new_membership.authorized_for?(@user, 'create')
          if new_membership.save
            @status = I18n.t('security.status.added_user', user_label: user.to_label, group_label: @record.to_label)
            updated_attributes = get_list_column_values(@record)
            updated_attributes['_lock_version_'] = @record.lock_version
            updated_attributes['_label_'] = @record.to_label
            @json['_id_'] = @record.id
            @json['item'] = updated_attributes
          else
            status = :not_acceptable
            @json['errors'] = new_membership.errors
          end
        else
          new_user_config = VueScaffold::User.vs_normalized_config.deep_dup # changed below (form groups)
          authorized_params = []
          params.keys.each do |k|
            next unless new_user_config['create']['columns'].include?(k)
            next unless VueScaffold::User.authorized_column_for?(@user, 'create', k)
            authorized_params << k
          end
          authorized_params = params.permit(authorized_params)
          new_user = VueScaffold::User.new(authorized_params)
          return unauthorized if new_user.respond_to?(:authorized_for?) && !new_user.authorized_for?(@user, 'create')
          if new_user.save
            new_membership = VueScaffold::Membership.new(group_id: @record.id, user_id: new_user.id)
            if params['role'].present?
                new_membership.role = params['role'].to_i
            end
            if new_membership.save
              @status = I18n.t('security.status.added_user', user_label: new_user.to_label, group_label: @record.to_label)
              updated_attributes = get_list_column_values(@record)
              updated_attributes['_lock_version_'] = @record.lock_version
              updated_attributes['_label_'] = @record.to_label
              @json['_id_'] = @record.id
              @json['item'] = updated_attributes
            else
              status = :not_acceptable
              @json['errors'] = new_membership.errors
            end
          else
            status = :not_acceptable
            @json['errors'] = new_user.errors
          end
        end
        respond(@json, status)
      else
        refresh_params = JSON.parse(params['_refresh_']) rescue {}
        create_button = { label: I18n.t('scaffold.buttons.create'), method: 'POST', url: @model.vs_member_path('add_user', id: @record.id), primary: true }
        if @nesting_parent_inverse_association_column
          create_button['params'] = { @nesting_parent_inverse_association.foreign_key => @nesting_parent_id }
          create_button['params'][@nesting_parent_inverse_association.foreign_type] = @nesting_parent_model.name if @nesting_parent_inverse_association.foreign_type
        end
        cancel_button = { label: I18n.t('scaffold.buttons.cancel'), cancel: true }
        buttons = [ create_button, cancel_button ]
        components = []
        new_user = VueScaffold::User.new
        new_user_config = VueScaffold::User.vs_normalized_config.deep_dup # changed below (form groups)
        new_user_columns = new_user_config['create']['columns'] rescue []
        roles = VueScaffold::Membership.assignable_roles(@user, @record.id)
        components << { 'label' => VueScaffold::Membership.human_attribute_name(:role), 'column' => 'role', 'value' => nil , 'ui' => 'select', 'options' => { 'select' => VueScaffold::Membership::ROLES.slice(*roles).transform_values { |v| I18n.t(v) }, 'description' => I18n.t('security.texts.role_scope') }, 'validated' => true } if roles.any?
        # the users who may be added, enabled ones only: a site admin, any of them;
        # others never a site admin or an immutable user (the membership rules refuse them: never offered)
        candidates = VueScaffold::User.authorized_query(@user).where(enabled: true).where.not(id: VueScaffold::Membership.where(group_id: @record.id).select(:user_id))
        candidates = candidates.where(admin: false, immutable: false) unless VueScaffold.admin_user?(@user)
        components << { 'label' => VueScaffold::User.model_name.human, 'column' => 'user', 'value' => (refresh_params['user_id']['value'] rescue '') , 'ui' => 'select', 'options' => { 'column' => 'user_id', 'dependencies' => new_user_columns, 'error' => nil, 'placeholder' => I18n.t('security.labels.new_user'), 'select' => candidates.reorder(:login).pluck(:id, :login).to_h }, 'validated' => true }
        groups = new_user_config['create']['groups']
        groups[0]['columns'].unshift('user')
        groups[1]['columns'].unshift('role')
        new_user_columns.each do |col|
          ui = new_user_config['columns'][col]['form_ui']
          next if ui.nil? || new_user_config['columns'][col].key?('association') || !VueScaffold::User.authorized_column_for?(@user, 'create', col)
          options = new_user_config['columns'][col]['options'] || {}
          options['description'] = new_user_config['columns'][col]['description']
          options['required'] = new_user_config['columns'][col]['required']
          options['disabled'] = !!refresh_params['user_id']['value'] rescue false
          options['error'] = nil
          options['input'] = false
          value = new_user.send(col)
          value = '' if value.nil?
          components << { 'label' => new_user_config['columns'][col]['label'], 'column' => col, 'value' => value, 'ui' => ui, 'options' => options, 'validated' => true }
        end
        @json.merge!({ '_panel_': { id: @record.id, path: @path, buttons: buttons, components: components, groups: groups, label: "#{@record.to_label} - #{I18n.t('scaffold.actions.create')} (#{VueScaffold::Membership.model_name.human})" } })
        respond(@json, :ok)
      end
    end
  end
end
