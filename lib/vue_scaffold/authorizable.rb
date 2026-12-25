module VueScaffold::Authorizable
  extend ActiveSupport::Concern
  included do
    has_many(:permissions, as: :item, class_name: 'VueScaffold::Permission', inverse_of: :item, dependent: :destroy) unless VueScaffold::NON_PERMISSIBLES.include?(self.name)
    # a tree's node never under itself (a cycle: its subtree would be its own ancestors)
    validate :parent_outside_own_subtree
  end

  ### Class methods ###

  class_methods do
    # returns ActiveRecord query
    def authorized_query(user, permission = 'read', opt = {})
      # sanity check: these non-permissible models must have this function overrided
      raise "#{self.name}: authorized query override missing" if VueScaffold::NON_PERMISSIBLES.include?(self.name)
      user = VueScaffold.principal(user) # (a visitor: the anonymous identity, Anonymous's grants)
      return self.none unless VueScaffold.principal?(user)
      user = user.simulated_user if user.simulated_user
      return self.none unless user.enabled
      return self.unscoped if user.admin?
      VueScaffold.cache_fetch('authorized_query', self.name, user.authorization_cache_key, permission, opt) do
        options = opt.merge({ user: user, permission: permission.to_s })
        options[:permissions] = VueScaffold.cache_fetch('permissions', permission.to_s, user.authorization_cache_key) { VueScaffold::Permission.unscoped.where(enabled: true, name: permission.to_s, group_id: user.grant_group_ids).to_a }
        self.get_query(options)
      end
    end

    # returns boolean
    def authorized_for?(user, permission = 'read', options = {})
      user = VueScaffold.principal(user)
      return false unless VueScaffold.principal?(user)
      user = user.simulated_user if user.simulated_user # (simulating: what that user may)
      return false unless user.enabled
      return true if user.admin?
      !VueScaffold.denied_query?(self.authorized_query(user, permission))
    end

    # returns boolean
    def authorized_column_for?(user, permission = 'read', col)
      user = VueScaffold.principal(user)
      return false unless VueScaffold.principal?(user)
      user = user.simulated_user if user.simulated_user # (simulating: what that user may)
      return false unless user.enabled
      return true if user.admin?
      return false if ['permissions'].include?(col.to_s) && self != VueScaffold::Group
      true
    end

    protected

    # A tree: the model's own `parent` association, its parent its own model
    # (belongs_to :parent, class_name: name). Other links to the model itself
    # (a template, a duplicate of) pass nothing down.
    def tree_association?(assoc) = assoc.name == :parent && !assoc.options[:polymorphic] && assoc.klass == self

    # the rows below `roots` in a tree (`assoc`: its parent, by the key it
    # names), at any depth; the reach stops at `fences` (denied for their
    # descendants: they and what's below them left out)
    def subtree_sql(assoc, roots, fences = [])
      table = quoted_table_name
      pk = connection.quote_column_name(primary_key)
      fk = connection.quote_column_name(assoc.foreign_key)
      key = connection.quote_column_name(assoc.association_primary_key)
      ids = roots.map { |id| connection.quote(id) }.join(', ')
      fenced = fences.any? ? " AND node.#{pk} NOT IN (#{fences.map { |id| connection.quote(id) }.join(', ')})" : ''
      "WITH RECURSIVE subtree(id, key) AS (" \
        "SELECT node.#{pk}, node.#{key} FROM #{table} node JOIN #{table} root ON node.#{fk} = root.#{key} WHERE root.#{pk} IN (#{ids})#{fenced} " \
        "UNION SELECT node.#{pk}, node.#{key} FROM #{table} node JOIN subtree ON node.#{fk} = subtree.key WHERE true#{fenced}" \
        ") SELECT id FROM subtree"
    end

    # returns ActiveRecord query
    def get_query(options, descendants = [])
      return self.none if descendants.include?(self.name) # prevent cyclic relationships
      return self.authorized_query(options[:user], options[:permission]) if VueScaffold::NON_PERMISSIBLES.include?(self.name)
      allow_ids = []
      deny_ids = []
      options[:permissions].each do |p|
        next unless self.name == p.item_type
        if options[:permission] == 'create'
          permissible = descendants.count > 0 ? p.permissible_descendants : (p.permissible_self && p.item_id.nil?)
        else
          permissible = descendants.count > 0 ? p.permissible_descendants : p.permissible_self
        end
        if permissible
          allow_ids << p.item_id
        else
          deny_ids << p.item_id
        end
      end
      # deny_all case
      return self.none if deny_ids.include?(nil)
      # allow_all case
      if allow_ids.include?(nil)
        q = self.unscoped
        q = q.where.not(id: deny_ids) if deny_ids.count > 0
        return q
      end
      # get initial query
      query = allow_ids.count > 0 ? self.unscoped.where(id: allow_ids) : self.none
      if !VueScaffold::NON_PERMISSIBLES.include?(self.name)
        # get parents'authorized query checking on descendants flag
        descendants += [ self.name ] # (this path's own: sibling parents reaching one ancestor each get it, not "cyclic")
        self.reflect_on_all_associations(:belongs_to).each do |assoc|
          if tree_association?(assoc) # a tree (its parent its own model): a node granted for its descendants reaches its subtree
            next if self.const_defined?(:SKIP_AUTHORIZATIONS) && self.const_get(:SKIP_AUTHORIZATIONS).include?(self)
            mine = options[:permissions].select { |p| p.item_type == self.name && p.item_id }
            fences = mine.reject(&:permissible_descendants).map(&:item_id) # (a deny for its descendants: the reach stops there)
            roots = mine.select(&:permissible_descendants).map(&:item_id) - fences # (granted and denied below it: denied, as in parent chains)
            query = query.or(self.unscoped.where("#{self.quoted_table_name}.#{connection.quote_column_name(primary_key)} IN (#{subtree_sql(assoc, roots, fences)})")) if roots.any?
          elsif assoc.options[:polymorphic]
            # the types declared (an empty table's too: its first row is
            # created under them) and any stored besides
            (VueScaffold::Paths.polymorphic_parents(self, assoc.name).map(&:name) | self.unscoped.distinct.pluck(assoc.foreign_type).compact).each do |poly_type|
              model = poly_type.safe_constantize rescue nil
              next if self.const_defined?(:SKIP_AUTHORIZATIONS) && self.const_get(:SKIP_AUTHORIZATIONS).include?(model)
              if VueScaffold.rules_pass_down?(model) # (a parent with rules of its own, the platform's models: nothing)
                assoc_q = model.get_query(options, descendants)
                query = query.or(self.unscoped.where("#{self.table_name}.#{assoc.foreign_type} = ? AND #{self.table_name}.#{assoc.foreign_key} IN (#{assoc_q.select(:id).to_sql})", poly_type)) unless VueScaffold.denied_query?(assoc_q)
              end
            end
          elsif VueScaffold.rules_pass_down?(assoc.klass) # (a parent with rules of its own, the platform's models: nothing)
            next if self.const_defined?(:SKIP_AUTHORIZATIONS) && self.const_get(:SKIP_AUTHORIZATIONS).include?(assoc.klass)
            assoc_q = assoc.klass.get_query(options, descendants)
            query = query.or(self.unscoped.where("#{self.table_name}.#{assoc.foreign_key} IN (#{assoc_q.select(assoc.join_primary_key).to_sql})")) unless VueScaffold.denied_query?(assoc_q)
          end
        end
      end
      query = query.where.not(id: deny_ids) if deny_ids.count > 0
      query
    end
  end

  ### Instance methods ###

  # A tree (tree_association?): a node is not its own parent, nor under one
  # of its own descendants
  def parent_outside_own_subtree
    assoc = self.class.reflect_on_association(:parent)
    return unless assoc && self.class.send(:tree_association?, assoc) && will_save_change_to_attribute?(assoc.foreign_key)
    key_column = assoc.association_primary_key
    own = self[key_column]
    current = self[assoc.foreign_key]
    seen = Set.new
    while current && own && seen.add?(current)
      return errors.add(:parent, I18n.t('scaffold.errors.parent_cycle')) if current.to_s == own.to_s
      current = self.class.unscoped.where(key_column => current).pick(assoc.foreign_key)
    end
  end

  # returns boolean
  # - use options[:column] for column authorization
  def authorized_for?(user, permission = 'read', options = {})
    unless self.persisted?
      # A new record must also be allowed under the parents it is being created in.
      return self.class.authorized_for?(user, permission, options) && placement_authorized_for?(user, permission)
    end
    user = VueScaffold.principal(user)
    return false unless VueScaffold.principal?(user)
    return false unless user.enabled
    user = user.simulated_user if user.simulated_user
    return true if user.admin?
    # an immutable user holds what its groups grant, like any user (only site
    # admins put it in groups, and only they change the user itself)
    # Moving a record to another parent is creating it under that parent.
    return false if permission.to_s == 'update' && parent_change_pending? && !placement_authorized_for?(user, 'create')
    # special case for 'create' permission
    # (creating below this record, granted on it: unless a grant on it denies that)
    if permission.to_s == 'create'
      below = VueScaffold::Permission.unscoped.where(enabled: true, name: 'create', item_type: self.class.name, item_id: self.id, group_id: user.grant_group_ids).pluck(:permissible_descendants)
      return true if below.any? && below.all?
    end
    q = self.class.authorized_query(user, permission)
    # provide id contrainsts to avoid N+1 queries overhead
    if options[:constraints]
      ids = VueScaffold.request_cache('ids', self.class.name, user.authorization_cache_key, permission, 'constraints', options[:constraints]) do
        q.where(id: options[:constraints]).ids
      end
      ids.include?(self.id)
    else
      q.exists?(id: self.id)
    end
  end

  # returns boolean
  # Whether `user` may hold this record, with its current parent links, under
  # `permission`. It answers for a row that may not exist yet, the same way
  # get_query scopes existing rows: allowed by a model-wide grant on this model
  # (self flag), or by a parent that its model's scope covers for children
  # (descendants flag, recursively up the chain). With neither, it is denied,
  # including records without a parent. Models outside the permission
  # framework (VueScaffold::NON_PERMISSIBLES) keep their own rules.
  def placement_authorized_for?(user, permission = 'create')
    user = VueScaffold.principal(user)
    return false unless VueScaffold.principal?(user)
    user = user.simulated_user if user.simulated_user
    return false unless user.enabled
    return true if user.admin?
    klass = self.class
    return true if VueScaffold::NON_PERMISSIBLES.include?(klass.name)
    permission = permission.to_s
    permissions = VueScaffold.cache_fetch('permissions', permission, user.authorization_cache_key) { VueScaffold::Permission.unscoped.where(enabled: true, name: permission, group_id: user.grant_group_ids).to_a }
    model_wide = permissions.select { |p| p.item_type == klass.name && p.item_id.nil? }
    return false if model_wide.any? { |p| !p.permissible_self } # model-wide deny
    return true if model_wide.any?(&:permissible_self)           # model-wide grant
    options = { user: user, permission: permission, permissions: permissions }
    klass.reflect_on_all_associations(:belongs_to).any? { |assoc| placed_under?(assoc, options) }
  end

  # returns boolean
  # Whether `user` may hold records of this model anywhere under
  # `permission`: a model-wide grant (its self flag), no model-wide deny.
  def placement_model_wide_for?(user, permission = 'create')
    user = VueScaffold.principal(user)
    return false unless VueScaffold.principal?(user) && user.enabled
    user = user.simulated_user if user.simulated_user
    return true if user.admin?
    permission = permission.to_s
    permissions = VueScaffold.cache_fetch('permissions', permission, user.authorization_cache_key) { VueScaffold::Permission.unscoped.where(enabled: true, name: permission, group_id: user.grant_group_ids).to_a }
    model_wide = permissions.select { |p| p.item_type == self.class.name && p.item_id.nil? }
    model_wide.any?(&:permissible_self) && model_wide.none? { |p| !p.permissible_self }
  end

  # returns boolean
  # Whether the parent this record's link `assoc` names lets `user` hold it
  # under `permission` by itself (a grant reaching its descendants): what
  # placement asks of any one of its parents. Model-wide grants aside (they
  # place a record anywhere, not under a given parent).
  def placement_parent_authorized_for?(user, assoc, permission = 'create')
    user = VueScaffold.principal(user)
    return false unless VueScaffold.principal?(user) && user.enabled
    user = user.simulated_user if user.simulated_user
    return true if user.admin?
    permission = permission.to_s
    permissions = VueScaffold.cache_fetch('permissions', permission, user.authorization_cache_key) { VueScaffold::Permission.unscoped.where(enabled: true, name: permission, group_id: user.grant_group_ids).to_a }
    placed_under?(assoc, { user: user, permission: permission, permissions: permissions })
  end

  private

  def placed_under?(assoc, options)
    klass = self.class
    parent_key = self[assoc.foreign_key]
    return false if parent_key.nil?
    parent_class = assoc.polymorphic? ? self[assoc.foreign_type].to_s.safe_constantize : assoc.klass
    return false unless VueScaffold.rules_pass_down?(parent_class) # (the platform's models: nothing)
    return false if klass.const_defined?(:SKIP_AUTHORIZATIONS) && klass.const_get(:SKIP_AUTHORIZATIONS).include?(parent_class)
    # (a tree's parent is its own model: as one reached from below, not a cycle)
    scope = parent_class.send(:get_query, options.dup, [ klass.send(:tree_association?, assoc) ? "#{klass.name} (child)" : klass.name ])
    return false if VueScaffold.denied_query?(scope)
    scope.where((assoc.polymorphic? ? parent_class.primary_key : assoc.join_primary_key) => parent_key).exists?
  end

  public

  # returns boolean
  def parent_change_pending?
    self.class.reflect_on_all_associations(:belongs_to).any? do |assoc|
      will_save_change_to_attribute?(assoc.foreign_key) || (assoc.polymorphic? && will_save_change_to_attribute?(assoc.foreign_type))
    end
  end

  # returns boolean: the model's rule for the column (a record's own rule
  # narrows it, never widens it)
  def authorized_column_for?(user, permission = 'read', col)
    self.class.authorized_column_for?(user, permission, col)
  end
end
