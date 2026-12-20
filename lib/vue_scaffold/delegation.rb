# Delegation down the group tree: group admins grant a child group no more
# than its parent group holds.
#
# - When a non-admin user (a group admin) grants or changes a permission of
#   a group that has a parent, it must be covered by the parent's enabled
#   permissions of the same name (Permission validation). Admins, code
#   running without a user (console, seeds, jobs), and the app's trusted
#   writes (VueScaffold.trusted_write: its code authorized the user for what
#   it grants) are not restricted.
# - When a group's permissions shrink (a permission deleted, disabled or
#   narrowed, a deny added) or the group moves, permissions of descendant groups that it
#   covered before and no longer covers are disabled, all the way down
#   (covered_permission_ids before the change, disable_lost! after). Grants
#   an admin made beyond the parent were never covered and stay untouched.
# - Deny entries (neither self nor descendants) grant nothing and are never
#   capped.
#
# "Covered" means the parent's permissions reach the same records the
# permission would, evaluated with the same rules as Authorizable.get_query:
#
#   self on a record          parent's scope of that model includes it
#   descendants on a record   parent's scope for children of that model
#                             includes it (descendants flags, up the chain)
#   model-wide (no record)    parent reaches every record: holds the
#                             model-wide grant with that flag, or every
#                             record of a parent model (a required link,
#                             NOT NULL) for its descendants, up the chain;
#                             and denies it on none of the records
module VueScaffold::Delegation
  module_function

  # Whether `permission` (unsaved or saved) fits under the enabled permissions
  # of group `parent_id`.
  # source: the parent's enabled permissions of that name, when the caller
  # has them already (a list's page: once a parent and name, not each row)
  def covered?(permission, parent_id, source: nil)
    return true if parent_id.nil? || deny?(permission)
    source ||= VueScaffold::Permission.unscoped.where(enabled: true, group_id: parent_id, name: permission.name).to_a
    klass = permission.item_type.to_s.safe_constantize
    return exact_match?(permission, source) unless permissible_model?(klass)
    model_wide = source.select { |p| p.item_type == klass.name && p.item_id.nil? }
    flags = []
    flags << :self if permission.permissible_self
    flags << :descendants if permission.permissible_descendants
    flags.all? do |flag|
      model_wide_grant = model_wide.any? { |p| flag_of(p, flag) } && model_wide.none? { |p| !flag_of(p, flag) }
      if permission.item_id.nil?
        # every record of the model: by a grant on it, or on every record of
        # a model each of its records belongs to; not if the parent denies some
        reaches_all?(klass, flag, source)
      elsif model_wide_grant
        # every record of the model, unless the parent denies this one
        source.none? { |p| p.item_type == klass.name && p.item_id == permission.item_id && !flag_of(p, flag) }
      else
        options = { user: nil, permission: permission.name.to_s, permissions: source }
        scope = flag == :self ? klass.send(:get_query, options) : klass.send(:get_query, options, [ '(delegation)' ])
        !VueScaffold.denied_query?(scope) && scope.where(klass.primary_key => permission.item_id).exists?
      end
    end
  end

  # Whether the cap applies to the user making the change: a group admin,
  # not an admin (nor code running without a user).
  # (a trusted write: the app's own, made for a user its code authorized,
  # e.g. an action giving grants its rule allows, beyond the user's group:
  # not capped, as code with no user)
  def capped_operator?
    return false if Thread.current[:vs_trusted_write]
    user = Thread.current[:current_user]
    user = user.simulated_user || user if user.respond_to?(:simulated_user)
    user.is_a?(VueScaffold::User) && !user.admin?
  end

  # ids of the enabled permissions of the given groups that their parent
  # covers now; groups: [[group id, parent id], ...]
  def covered_permission_ids(groups)
    groups.flat_map do |group_id, parent_id|
      next [] if parent_id.nil?
      VueScaffold::Permission.unscoped.where(group_id: group_id, enabled: true).select { |p| !deny?(p) && covered?(p, parent_id) }.map(&:id)
    end
  end

  # Disables those of `ids` that lost their cover (and, through the same
  # callbacks, what they covered below). Runs inside the caller's
  # transaction; each change is audited and signals live clients.
  def disable_lost!(ids)
    return if ids.blank?
    Array(ids).uniq.each do |id|
      # read afresh: disabling one disables what it covered below, which may be among ids
      permission = VueScaffold::Permission.unscoped.includes(:group).find_by(id: id, enabled: true)
      permission.update!(enabled: false) if permission && !covered?(permission, permission.group&.parent_id)
    end
  end

  # When a grant is deleted (with its record, its group, or alone): whether
  # its parent group covered it then, kept in its audit entry. Recovered, it
  # is turned off if it no longer is (VueScaffold::Permission.recycle_recover_callback),
  # as when a parent group loses a grant; one never covered (a site admin's
  # beyond the parent) comes back as it was.
  def deleted_meta(permission)
    parent_id = permission.group&.parent_id
    return nil if parent_id.nil? || !permission.enabled || deny?(permission)
    covered?(permission, parent_id) ? { 'covered' => true } : nil
  end

  # Enabled permissions that exceed their parent group (granted by an admin,
  # or before delegation existed): [[group name, permission label], ...].
  def uncovered
    VueScaffold::Permission.unscoped.joins(:group).where(enabled: true).where.not(groups: { parent_id: nil }).includes(:group).filter_map do |permission|
      [ permission.group.name, permission.to_label ] unless covered?(permission, permission.group.parent_id)
    end
  end

  # Whether the permissions reach every record of the model for the flag,
  # as Authorizable.get_query does: a model-wide grant with it, or, for each
  # record, its parent's model reached whole for its descendants, by a link
  # every record has (belongs_to, its column NOT NULL: none can be without
  # one); no record or model-wide entry of the model denying the flag.
  def reaches_all?(klass, flag, source, seen = [])
    return false if seen.include?(klass.name) || !permissible_model?(klass)
    mine = source.select { |p| p.item_type == klass.name }
    return false if mine.any? { |p| !flag_of(p, flag) }
    return true if mine.any? { |p| p.item_id.nil? }
    klass.reflect_on_all_associations(:belongs_to).any? do |assoc|
      next false if assoc.options[:polymorphic] || klass.send(:tree_association?, assoc)
      parent = begin
        assoc.klass
      rescue NameError, ArgumentError # (a parent model that doesn't load: reaches nothing)
        next false
      end
      next false unless VueScaffold.rules_pass_down?(parent)
      next false if klass.const_defined?(:SKIP_AUTHORIZATIONS) && klass.const_get(:SKIP_AUTHORIZATIONS).include?(parent)
      column = klass.columns_hash[assoc.foreign_key.to_s]
      column && !column.null && reaches_all?(parent, :descendants, source, seen + [ klass.name ])
    end
  end

  def deny?(permission) = !permission.permissible_self && !permission.permissible_descendants

  def flag_of(permission, flag) = flag == :self ? permission.permissible_self : permission.permissible_descendants

  def permissible_model?(klass)
    klass.is_a?(Class) && klass.respond_to?(:get_query, true) && !VueScaffold::NON_PERMISSIBLES.include?(klass.name)
  end

  # Models outside the permission framework: only the same grant passes.
  def exact_match?(permission, source)
    source.any? do |p|
      p.item_type == permission.item_type && p.item_id == permission.item_id &&
        (!permission.permissible_self || p.permissible_self) && (!permission.permissible_descendants || p.permissible_descendants)
    end
  end
end
