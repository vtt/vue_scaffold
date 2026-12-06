# Platform model: the behaviour of VueScaffold::Permission
# (app/models/vue_scaffold/permission.rb includes it).
module VueScaffold::Models::Permission
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    belongs_to :group, inverse_of: :permissions

    belongs_to :item, polymorphic: true, required: false

    validates :name, uniqueness: { scope: [ :group_id, :item_type, :item_id ] }

    # site-wide permissions (dashboard, help) are for no model or record, and
    # grant themselves (self); every other permission names a model
    before_validation :site_wide_grant, if: :site_wide?
    validates :item_type, presence: true, unless: :site_wide?

    # group admins grant a child group no more than its parent holds (VueScaffold::Delegation)
    validate :covered_by_parent_group, if: -> { enabled && (new_record? || grant_changing?) && VueScaffold::Delegation.capped_operator? }

    # what this group grants may shrink: disable what its child groups lose cover for
    before_save :note_covered_below, if: -> { new_record? || grant_changing? } # (a new entry may deny what a child's grant covered)
    before_destroy :note_covered_below
    after_save :disable_lost_below, if: -> { @covered_below }
    after_destroy :disable_lost_below

    after_commit :update_authorization_cache_key

  end

  class_methods do
    def authorized_query(user, permission = 'read', options = {})
      return self.none unless user.is_a?(VueScaffold::User)
      return self.none unless user.enabled
      user = user.simulated_user if user.simulated_user
      return self.unscoped if user.admin?
      return self.none if user.immutable
      case permission.to_s
      when 'read'
        self.unscoped.where(group_id: user.group_ids(true))
      when 'create', 'update', 'delete'
        # group admins grant permissions to the groups below the ones they administer
        ids = user.subordinate_group_ids
        ids.empty? ? self.none : self.unscoped.where(group_id: ids)
      when 'recycle', 'recover', 'expunge'
        # group admins: the deleted permissions of the groups below theirs (recycle_scope, per record)
        user.administered_group_ids.count > 0 ? self.unscoped : self.none
      else
        self.none
      end
    end

    # Recovered grants (inserted without callbacks): their groups' users
    # rebuild their cached rights (Anonymous's: everyone), as on any change
    def recycle_recover_callback(ids = [])
      # covered by their parent group when deleted, and no longer: off, as when
      # a parent group loses a grant (whoever recovers them; never covered,
      # a site admin's beyond the parent: as they were)
      covered = VueScaffold::Audit.unscoped.where(item_type: name, item_id: ids, event: 'deleted').where("audits.meta ->> 'covered' = 'true' AND (audits.meta ->> 'recycled') IS NULL").pluck(:item_id)
      VueScaffold.trusted_write { VueScaffold::Delegation.disable_lost!(covered) } if covered.any?
      group_ids = unscoped.where(id: ids).distinct.pluck(:group_id)
      VueScaffold::Group.anonymous_changed! if group_ids.include?(VueScaffold::Models::Group::ANONYMOUS_ID)
      user_ids = VueScaffold::Membership.unscoped.where(group_id: group_ids).distinct.pluck(:user_id)
      return if user_ids.empty?
      VueScaffold::User.unscoped.where(id: user_ids).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP)
      VueScaffold::Live.permissions_changed(user_ids)
    end

    # Group admins see, recover and expunge the deleted permissions of the
    # groups below the groups they administer (as they deleted them).
    def recycle_scope(user, audits, permission = 'recycle')
      user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
      return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
      return audits if user.admin?
      return audits.none if user.immutable
      audits.where("(audits.data -> 'attributes' ->> 'group_id') IN (?)", user.subordinate_group_ids.map(&:to_s).presence || [ '' ])
    end

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.respond_to?(:authorized_query) ? self.authorized_query(user) : self.unscoped # (visitors too: their rules, never every record)
      query = query.joins(:group).reorder('groups.name, permissions.name')
      query = query.where("CONCAT(permissions.name, ' (', groups.name, ')') ILIKE ?", "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, Arel.sql("CONCAT(permissions.name, ' (', groups.name, ')')"))
    end

    def vs_config
      {
        menu: { name: 'security.permissions', parent: 'security', i18n: 'activerecord.models.permission,2', label: 'Permissions', icon: 'fa-key', order: 400 },
        create: {
          columns: [ :group, :name, :item, :description, :enabled, :permissible_self, :permissible_descendants ],
          groups: [
            {
              label: 'Permissible',
              columns: [ :permissible_self, :permissible_descendants ]
            }
          ]
        },
        list: {
          columns: [ :group, :name, :item_type, :item, :description, :enabled, :permissible ]
        },
        show: {
          columns: [ :id, :group, :name, :item_type, :item, :description, :enabled, :permissible_self, :permissible_descendants ]
        },
        columns: {
          group: { css_class: 'vs-tight', search_sql: 'groups.name', sort_sql: 'groups.name' },
          item: {
            css_class: 'vs-tight',
            options: { dependencies: [ :permissible_self ] }
          },
          item_type: { css_class: 'vs-center' },
          name: {
            css_class: 'vs-center',
            description: :'security.texts.site_wide_permissions',
            form_ui: :select,
            options: {
              dependencies: [ :permissible_self ],
              select: VueScaffold::Models::Permission.names.to_h { |k| [ k, k ] }
            }
          },
          permissible: { css_class: 'vs-tight', ui: 'checkbox-multiple' }
        },
        search: { 
          columns: [ :group, :item_type, :description, :enabled, :permissible_self, :permissible_descendants ],
          text: [ 'group', 'item_type', 'name', 'description' ]
        },
        sorting: { group: :asc, name: :asc, enabled: :asc }
      }
    end
  end

  NON_PERMISSIBLES = VueScaffold::NON_PERMISSIBLES

  # site-wide permissions: given to a group with no model or record
  # (VueScaffold::User#site_permission?)
  SITE_WIDE = %w[dashboard help].freeze

  NAMES = ([ 'create', 'read', 'update', 'delete', 'recycle', 'expunge', 'recover', 'serialize', 'deserialize', 'comment' ] + SITE_WIDE).freeze

  # Permission names offered on the Permissions screen: the built-in ones, the
  # app's own (VueScaffold.config.permissions), and those its models' custom
  # actions declare (actions: { archive: { permission: 'archive' } }).
  # Permissions are plain names: any name works in authorized_for?.
  def self.names
    declared = VueScaffold::Paths.registry.values.flat_map do |model|
      next [] if model.include?(VueScaffold::Models::Permission) # its own config asks for these names
      (model.vs_config.deep_stringify_keys['actions'] || {}).values.filter_map { |a| a['permission'].to_s.presence if a.is_a?(Hash) }
    rescue StandardError
      []
    end
    (NAMES + Array(VueScaffold.config.permissions).map(&:to_s) + declared).uniq
  end

  def site_wide? = SITE_WIDE.include?(name.to_s)

  def site_wide_grant
    self.item_type = nil
    self.item_id = nil
    self.permissible_self = true
    self.permissible_descendants = false
  end

  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User)
    return false unless user.enabled
    user = user.simulated_user if user.simulated_user
    return true if user.admin?
    return false if user.immutable
    case permission.to_s
    when 'read'
      # as the list shows them (authorized_query)
      !self.persisted? || self.class.authorized_query(user, 'read').exists?(id: self.id)
    when 'create', 'update', 'delete'
      # in a group below the managed ones (before and after a change); what it
      # may grant is capped by the group's parent (validation)
      groups = user.subordinate_group_ids
      return false if permission.to_s == 'create' && self.persisted?
      groups.include?(self.group_id) && (!self.persisted? || groups.include?(self.group_id_in_database))
    when 'recycle', 'expunge'
      below_administered?(user)
    when 'recover'
      # as granting it: no more than the parent group holds now (recovering
      # skips the validations). A group of a subtree being recovered is
      # below them again (read live).
      below_administered?(user) && (!self.enabled || VueScaffold::Delegation.covered?(self, VueScaffold::Group.unscoped.where(id: group_id).pick(:parent_id)))
    else
      false
    end
  end

  def permissible
    [
      { label: VueScaffold::Permission.human_attribute_name(:permissible_self), value: self.permissible_self },
      { label: VueScaffold::Permission.human_attribute_name(:permissible_descendants), value: self.permissible_descendants },
    ]
  end

  def permissible_self
    self['permissible_self'] = false if self.name == 'create' && self.item_id
    self['permissible_self']
  end

  def to_label
    "#{self.group.try(:to_label)} / #{self.item_type} ~ #{self.item.try(:to_label)} / #{self.name}"
  end

  # The parent group's name when this enabled grant reaches further than the
  # parent's permissions do (a site admin's grant; group managers' are
  # refused), else nil
  def exceeding_parent
    return nil unless enabled
    parent_id = VueScaffold::Group.unscoped.where(id: group_id).pick(:parent_id)
    return nil if parent_id.nil? || VueScaffold::Delegation.covered?(self, parent_id)
    VueScaffold::Group.unscoped.where(id: parent_id).pick(:name)
  end

  # Said after a save (VueScaffold::Handler): a site admin who granted more
  # than the parent group holds is told so (it is saved: admins may)
  def vs_save_notice(user)
    return nil unless user.try(:admin?) && (group = exceeding_parent)
    { label: I18n.t('security.texts.exceeds_parent_title'), text: I18n.t('security.texts.exceeds_parent_notice', group: group) }
  end

  private

  # whether its group is below a group the user administers (read live)
  def below_administered?(user)
    parent_id = VueScaffold::Group.unscoped.where(id: group_id).pick(:parent_id)
    user.role_over_group?(parent_id, VueScaffold::Membership::ADMIN)
  end

  def covered_by_parent_group
    parent_id = VueScaffold::Group.unscoped.where(id: group_id).pick(:parent_id)
    return if VueScaffold::Delegation.covered?(self, parent_id)
    errors.add(:base, I18n.t('security.errors.exceeds_parent_group', group: VueScaffold::Group.unscoped.where(id: parent_id).pick(:name)))
  end

  GRANT_ATTRIBUTES = %w[enabled name item_type item_id permissible_self permissible_descendants group_id].freeze

  def grant_changing? = (changes_to_save.keys & GRANT_ATTRIBUTES).any?

  def note_covered_below
    groups = VueScaffold::Group.unscoped.where(parent_id: [ group_id_in_database, group_id ].compact.uniq).pluck(:id, :parent_id)
    @covered_below = VueScaffold::Delegation.covered_permission_ids(groups)
  end

  def disable_lost_below
    ids, @covered_below = @covered_below, nil
    VueScaffold::Delegation.disable_lost!(ids)
  end

  # Users of the group (and of the one it was moved from) rebuild their
  # cached permissions.
  def update_authorization_cache_key
    group_ids = [ group_id, *previous_changes['group_id'] ].compact.uniq
    VueScaffold::Group.anonymous_changed! if group_ids.include?(VueScaffold::Models::Group::ANONYMOUS_ID) # (everyone holds those)
    user_ids = VueScaffold::Membership.unscoped.where(group_id: group_ids).distinct.pluck(:user_id)
    VueScaffold::User.unscoped.where(id: user_ids).update_all(VueScaffold::AUTHORIZATION_CACHE_BUMP)
    VueScaffold::Live.permissions_changed(user_ids)
  end

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    # List: a grant beyond what the parent group holds (a site admin's)
    # stands out, saying so when pointed at
    def permission_name_column(record, config)
      group = record.exceeding_parent
      return { style: nil, value: record.name } unless group
      title = I18n.t('security.errors.exceeds_parent_group', group: group)
      { style: 'color: #b86e00; font-weight: 600', value: record.name, sort_value: record.name,
        html: %(<span title="#{ERB::Util.h(title)}"><i class="fas fa-exclamation-triangle" aria-hidden="true"></i> #{ERB::Util.h(record.name)}</span>) }
    end

    def permission_group_form_column(record, config)
      options = config[:options] || {}
      query = VueScaffold::Group.unscoped
      query = query.where(id: @user.subordinate_group_ids) unless @user.try(:admin)
      # group admins grant only to the groups below the ones they administer
      { 'ui' => 'select', 'options' => options.merge({ 'column' => 'group_id', 'select' => query.reorder(:created_at, :id).pluck(:id, :name) }), 'value' => record.try(:group_id) }
    end

    def permission_permissible_self_form_column(record, config)
      value = record.try(:permissible_self)
      options = config[:options] || {}
      if record.try(:name) == 'create' && record.try(:item_id)
        options[:disabled] = true
        value = false
      end
      { 'ui' => 'checkbox', 'options' => options, 'value' => value }
    end
  end
end
