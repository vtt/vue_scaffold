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

    # a model's own permission (vs_config permissions:) is granted on that
    # model only (any of the models declaring it)
    validate :own_permission_on_its_model, if: -> { new_record? || will_save_change_to_name? || will_save_change_to_item_type? } # (not when it's only turned off: a revocation never fails on it)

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
    # Applied from another node (replication, §9.8): what the change means to
    # open pages here (the authorization caches follow the replicated
    # authorization_cache_key by themselves).
    def vs_on_replicated(_changes) = VueScaffold::Live.everyone_permissions_changed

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
      query = query.joins(:group).reorder(Arel.sql("CONCAT(permissions.name, ' (', groups.name, ')'), permissions.id")) # (by the label shown, a to z)
      query = query.where("CONCAT(permissions.name, ' (', groups.name, ')') ILIKE ?", "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, Arel.sql("CONCAT(permissions.name, ' (', groups.name, ')')"))
    end

    def vs_config
      {
        menu: { name: 'security.permissions', parent: 'security', i18n: 'activerecord.models.permission,2', label: 'Permissions', icon: 'fa-key', order: 400 },
        create: {
          columns: [ :group, :item, :name, :description, :enabled, :permissible_self, :permissible_descendants ], # (the model first: it decides the names offered)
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
            options: { dependencies: [ :permissible_self, :name ] } # (its type too: the names offered follow it)
          },
          item_type: { css_class: 'vs-center' },
          name: {
            css_class: 'vs-center',
            description: :'security.texts.site_wide_permissions',
            form_ui: :select,
            options: {
              dependencies: [ :permissible_self ],
              select: VueScaffold::Models::Permission.names.to_h { |k| [ k, VueScaffold::Models::Permission.label(k) ] }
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

  # A permission's name for people: security.permission_names.<name> (the
  # built-in ones translated by the gem; an app translates its models' own,
  # e.g. mail_read: Mail read), else the name humanized (mail_read: Mail read)
  # (in the current language, or the default one when it's no longer enabled:
  # a config built after a language went never fails)
  def self.label(name)
    locale = I18n.locale_available?(I18n.locale) ? I18n.locale : I18n.default_locale
    I18n.t(name.to_s, scope: 'security.permission_names', default: name.to_s.humanize, locale: locale)
  end

  # site-wide permissions: given to a group with no model or record
  # (VueScaffold::User#site_permission?)
  SITE_WIDE = %w[dashboard help].freeze

  NAMES = ([ 'create', 'read', 'update', 'delete', 'recycle', 'expunge', 'recover', 'serialize', 'deserialize', 'comment' ] + SITE_WIDE).freeze

  # Permission names. Global ones are offered for any grant: the built-in
  # ones and the app's own (VueScaffold.config.permissions). A model's own
  # are those it declares (vs_config permissions: %w[archive]) and those its
  # custom actions declare that aren't global (actions: { archive:
  # { permission: 'archive' } }): offered, and granted, on that model and on
  # the models above it (a grant on a project, with descendants, reaches its
  # tasks: the parents a belongs_to passes grants down from). Several models
  # may declare the same name; none may declare a global one (the app
  # doesn't start: check_model_permissions!). Checking takes any name
  # (authorized_for?).
  def self.global_names = (NAMES + Array(VueScaffold.config.permissions).map(&:to_s)).uniq

  # model name => the names it declares, and the models above it (cached
  # with the configs: VueScaffold::Model.clear_configs)
  OWN_NAMES = Concurrent::Map.new
  ANCESTORS = Concurrent::Map.new

  def self.own_names(model)
    return [] unless model.respond_to?(:vs_config) && !model.include?(VueScaffold::Models::Permission) # (its own config asks for these names)
    declared = OWN_NAMES.compute_if_absent(model.name) do
      config = (model.vs_config || {}).deep_stringify_keys
      actions = (config['actions'] || {}).values.filter_map { |a| a['permission'].to_s.presence if a.is_a?(Hash) }
      (Array(config['permissions']).map(&:to_s) + actions).uniq.freeze
    rescue StandardError
      [].freeze
    end
    declared - global_names
  end

  # the models whose grants reach model's records: its parents (belongs_to,
  # polymorphic ones by the models pointing at it), theirs, and so on
  def self.ancestors(model)
    ANCESTORS.compute_if_absent(model.name) do
      found = []
      queue = [ model ]
      while (current = queue.shift)
        parents_of(current).each { |parent| next if parent == model || found.include?(parent); found << parent; queue << parent }
      end
      found.freeze
    end
  end

  def self.parents_of(model)
    return [] if VueScaffold::NON_PERMISSIBLES.include?(model.name) || !model.respond_to?(:reflect_on_all_associations)
    skipped = model.const_defined?(:SKIP_AUTHORIZATIONS) ? Array(model.const_get(:SKIP_AUTHORIZATIONS)) : []
    model.reflect_on_all_associations(:belongs_to).flat_map do |assoc|
      parents = if assoc.polymorphic?
        VueScaffold::Paths.registry.values.select do |other|
          other.reflect_on_all_associations.any? { |a| %i[has_many has_one].include?(a.macro) && a.options[:as] == assoc.name && (a.klass == model rescue false) }
        end
      else
        [ (assoc.klass rescue nil) ].compact
      end
      parents.select { |parent| VueScaffold.rules_pass_down?(parent) && !skipped.include?(parent) }
    end.uniq
  end

  # where a name may be granted: nil for any model (a global one), else the
  # model names (those declaring it, and the models above them)
  def self.grantable_on(name)
    owners = VueScaffold::Paths.registry.values.select { |model| own_names(model).include?(name.to_s) }
    return nil if owners.empty?
    (owners + owners.flat_map { |model| ancestors(model) }).uniq.map(&:name)
  end

  # the names offered for a grant on item_type (none: the global ones only):
  # the global ones, its own, and those of the models below it
  def self.names_for(item_type)
    return global_names if item_type.blank?
    below = VueScaffold::Paths.registry.values.select { |model| model.name == item_type.to_s || ancestors(model).any? { |a| a.name == item_type.to_s } }
    (global_names + below.flat_map { |model| own_names(model) }).uniq
  end

  # every name: the global ones and every model's own (the list's filter)
  def self.names = (global_names + VueScaffold::Paths.registry.values.flat_map { |model| own_names(model) }).uniq

  # At boot (and each reload): a model declaring a global name (vs_config
  # permissions:) stops the app, naming it
  def self.check_model_permissions!
    global = global_names
    VueScaffold::Paths.registry.each_value do |model|
      next if model.include?(VueScaffold::Models::Permission)
      declared = Array((model.vs_config || {}).deep_stringify_keys['permissions']).map(&:to_s)
      clash = declared & global
      next if clash.empty?
      raise VueScaffold::ConfigError, "#{model.name}.vs_config permissions: #{clash.join(', ')} #{clash.size > 1 ? 'are' : 'is'} global (built in, or config.permissions): " \
                                      'a model declares only its own (a global one is offered on every model already)'
    end
  end

  def own_permission_on_its_model
    allowed = VueScaffold::Models::Permission.grantable_on(name)
    return if allowed.nil? || allowed.include?(item_type.to_s)
    models = allowed.map { |model| model.safe_constantize&.model_name&.human(count: 2) || model }
    errors.add(:name, I18n.t('security.errors.own_permission', name: name, models: models.to_sentence))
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
  # (page: what a list's page has looked up for all its rows already, a
  # Hash: :parents, group id => [parent id, parent name]; :sources, [parent
  # id, name] => the parent's enabled permissions of that name)
  def exceeding_parent(page = nil)
    return nil unless enabled
    if page
      parent_id, parent_name = page[:parents][group_id]
      return nil if parent_id.nil?
      source = page[:sources][[ parent_id, name ]]
      return VueScaffold::Delegation.covered?(self, parent_id, source: source) ? nil : parent_name
    end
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
      # the page's groups' parents, in one query; each parent's grants of a
      # name once (record.exceeding_parent asked row by row: a query or two each)
      @permission_page ||= begin
        rows = @records || [ record ]
        parent_ids = VueScaffold::Group.unscoped.where(id: rows.map(&:group_id).uniq).where.not(parent_id: nil).pluck(:id, :parent_id).to_h
        names = VueScaffold::Group.unscoped.where(id: parent_ids.values.uniq).pluck(:id, :name).to_h
        sources = VueScaffold::Permission.unscoped.where(enabled: true, group_id: parent_ids.values.uniq, name: rows.map(&:name).uniq).group_by { |p| [ p.group_id, p.name ] }
        sources.default_proc = ->(hash, key) { hash[key] = [] } # (a parent without grants of that name: none)
        { parents: parent_ids.transform_values { |parent_id| [ parent_id, names[parent_id] ] }, sources: sources } # (a group without a parent: none)
      end
      group = record.exceeding_parent(@permission_page)
      label = VueScaffold::Models::Permission.label(record.name)
      return { style: nil, value: label, sort_value: record.name } unless group
      title = I18n.t('security.errors.exceeds_parent_group', group: group)
      { style: 'color: #b86e00; font-weight: 600', value: label, sort_value: record.name,
        html: %(<span title="#{ERB::Util.h(title)}"><i class="fas fa-exclamation-triangle" aria-hidden="true"></i> #{ERB::Util.h(label)}</span>) }
    end

    # the names offered: the global ones, and the chosen model's own (the
    # type's select refreshes it); a name it holds already stays offered
    def permission_name_form_column(record, config)
      names = VueScaffold::Models::Permission.names_for(record.try(:item_type))
      names |= [ record.name ] if record.try(:name).present?
      { 'ui' => 'select', 'options' => (config[:options] || {}).merge('select' => names.to_h { |n| [ n, VueScaffold::Models::Permission.label(n) ] }), 'value' => record.try(:name) }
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
