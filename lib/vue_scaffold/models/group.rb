# Platform model: the behaviour of VueScaffold::Group
# (app/models/vue_scaffold/group.rb includes it).
module VueScaffold::Models::Group
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    belongs_to :parent, class_name: 'VueScaffold::Group', required: false, inverse_of: :children

    has_many :children, class_name: 'VueScaffold::Group', foreign_key: 'parent_id', inverse_of: :parent

    has_many :memberships, inverse_of: :group

    has_many :permissions, inverse_of: :group

    has_many :users, through: :memberships, inverse_of: :groups

    validates :name, uniqueness: true

    validate :parent_outside_own_subtree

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
        # every enabled group is listed (to request joining it); only the
        # groups the user has access to show more than their name and
        # description (authorized_column_for?)
        self.unscoped.where(enabled: true)
      else
        self.none
      end
    end

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.authorized_query(user)
      query = query.reorder(:name)
      query = query.where('name ILIKE ?', "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, :name)
    end

    # The groups `user` has access to: theirs and the groups below them.
    def accessible_ids(user)
      return [] unless user.is_a?(VueScaffold::User)
      user = user.simulated_user if user.simulated_user
      VueScaffold.request_cache(:vs_accessible_group_ids, user.id) { user.group_ids(true) }
    end

    # Audit trail and comments: only of the groups the user has access to.
    def vs_detail_query(user)
      return authorized_query(user, 'read') if user.is_a?(VueScaffold::User) && (user.simulated_user || user).admin?
      unscoped.where(id: accessible_ids(user))
    end

    # The enabled column is for site admins only (no one else sees a disabled group).
    def authorized_column_for?(user, permission = 'read', col)
      return false if col.to_s == 'enabled' && !(user.is_a?(VueScaffold::User) && (user.simulated_user || user).admin?)
      super
    end

    # "Request to join": a signed-in user (not a site admin) on an enabled
    # group they have never asked for or belonged to (a rejected request
    # stays, so they cannot ask again).
    def join_authorized_for?(user, record = nil, options = {})
      return false unless user.is_a?(VueScaffold::User) && user.enabled
      user = user.simulated_user if user.simulated_user
      return false if user.admin? || user.immutable
      return true unless record
      record.enabled && !VueScaffold.request_cache(:vs_membership_group_ids, user.id) { VueScaffold::Membership.unscoped.where(user_id: user.id).pluck(:group_id) }.include?(record.id)
    end

    # group managers and admins add users to their groups (and subgroups)
    def add_user_authorized_for?(user, record = nil, options ={})
      return false unless user.is_a?(VueScaffold::User)
      return true if user.admin?
      record ? user.managing_group_ids(true).include?(record.id) : user.managing_group_ids.count > 0
    end

    def vs_config
      {
        menu: { name: 'security.groups', parent: 'security', i18n: 'activerecord.models.group,2', label: 'Groups', icon: 'fa-user-tag', order: 100 },
        actions: {
          'add_user': { icon: 'fa-user-plus', label: :'security.actions.add_user', type: 'member' },
          # hidden on groups the user already belongs to or asked for
          'join': { icon: 'fa-door-open', label: :'security.actions.join_group', confirm: true, confirm_text: :'security.texts.join_group_confirm', hidden: true, method: 'POST', type: 'member' }
        },
        batch: { columns: [ :description, :enabled ] },
        create: {
          columns: [ :parent, :name, :description, :enabled ]
        },
        update: {
          columns: [ :parent, :name, :description, :enabled ]
        },
        list: {
          columns: [ :name, :description, :enabled, :permissions, :memberships ]
        },
        show: {
          columns: [ :id, :parent, :name, :description, :enabled, :permissions, :memberships ]
        },
        columns: {
          name: { css_class: 'vs-tight', sort_sql: 'name collate "C"' }
        },
        sorting: { name: :asc }
      }
    end
  end

  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User)
    return false unless user.enabled
    user = user.simulated_user if user.simulated_user
    return true if user.admin?
    return false if user.immutable
    case permission.to_s
    when 'read'
      # every enabled group (its details only where the user has access: authorized_column_for?)
      self.enabled
    when 'create'
      # a child of a group the group admin administers (at any depth)
      !self.persisted? && self.parent_id.present? && user.administered_group_ids(true).include?(self.parent_id)
    when 'update'
      # a group below the administered ones, staying below them
      self.persisted? && user.subordinate_group_ids.include?(self.id) && user.administered_group_ids(true).include?(self.parent_id)
    when 'delete'
      self.persisted? && user.subordinate_group_ids.include?(self.id)
    else
      false
    end
  end

  # A group the user has no access to shows only its name and description.
  def authorized_column_for?(user, permission = 'read', col)
    return false unless super
    return true if permission.to_s != 'read' || %w[name description].include?(col.to_s)
    user = user.simulated_user if user.simulated_user
    user.admin? || VueScaffold::Group.accessible_ids(user).include?(self.id)
  end

  # ids of this group and the groups above it
  def ancestor_and_self_ids(id = self.id)
    return [] if id.blank?
    VueScaffold::Group.unscoped.from("(with recursive chain(id, parent_id) as (select id, parent_id from admin.groups where id = #{VueScaffold::Group.connection.quote(id)} UNION select groups.id, groups.parent_id from chain, admin.groups groups where groups.id = chain.parent_id) select id from chain) as groups").pluck(Arel.sql('groups.id'))
  end

  def nested_groups
    return self.none unless self.persisted?
    VueScaffold::Group.unscoped.where("id in (with recursive nested_groups(id) as (select id from admin.groups where id = '#{self.id}' UNION select groups.id from nested_groups, admin.groups groups where groups.parent_id = nested_groups.id) select id from nested_groups)")
  end

  def to_label
    self.name
  end

  private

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
    # Request to join the group: a pending membership, which grants nothing
    # until one of the group's managers approves it; they are told by email.
    def action_join
      return halt(:not_found) unless @record
      return unauthorized unless VueScaffold::Group.join_authorized_for?(@user, @record)
      membership = VueScaffold::Membership.create!(user: @user, group: @record, role: VueScaffold::Membership::MEMBER,
                                                   status: VueScaffold::Membership::PENDING, enabled: false)
      VueScaffold::Membership.notify_request(membership)
      Thread.current[:request_cache]&.delete([ :vs_membership_group_ids, @user.id ]) # the row no longer offers it
      @status = I18n.t('security.status.requested', group: @record.name)
      @json['_message_'] = { label: I18n.t('security.texts.group_join_title'), text: I18n.t('security.texts.group_join_text'), css_class: 'is-success' }
      @json['_id_'] = @record.id
      @json['item'] = get_list_column_values(@record).merge('_actions_' => member_actions_for(@record), '_lock_version_' => @record.lock_version, '_label_' => @record.to_label)
      respond(@json, :created)
    end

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
        components << { 'label' => VueScaffold::User.model_name.human, 'column' => 'user', 'value' => (refresh_params['user_id']['value'] rescue '') , 'ui' => 'select', 'options' => { 'column' => 'user_id', 'dependencies' => new_user_columns, 'error' => nil, 'placeholder' => I18n.t('security.labels.new_user'), 'select' => VueScaffold::User.authorized_query(@user).where.not(admin: true, id: VueScaffold::Membership.where(group_id: @record.id).pluck(:user_id)).reorder(:login).pluck(:id, :login).to_h }, 'validated' => true }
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
