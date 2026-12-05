# Every record a request or socket command writes is authorized for the
# person signed in, whatever code writes it (an action, a column hook, a
# custom action, a before_ or around callback). The check comes last, right
# before the row is written, so what before_ callbacks changed is checked
# too. Once the row is written, its after_ callbacks (after_create,
# after_update, after_save, after_destroy, after_commit) are the system's:
# what they write (a new language's group, a counter) isn't checked. The
# records a delete takes with it (dependent: :destroy) go with it. Before
# the record is written:
#
# - create: the user may create this record where it is placed, and may
#   write each column it sets
# - update: the user may update the record as it was (the stored row) and as
#   it will be (moving it under another parent is creating it there), and
#   may write each column that changes
# - delete: the user may delete it; what its associations delete with it
#   (dependent: :destroy) is part of that delete
#
# A custom action that declares a permission (actions: { publish:
# { permission: 'publish' } }) writes the records of its model it is allowed
# on with that permission instead of update (or create): holding 'publish'
# on a post lets the publish action change it. Its other writes, and every
# delete, take the usual permissions.
#
# A refused write raises VueScaffold::WriteRefused, which rolls the
# transaction back. Writes the platform makes on its own behalf outside a
# record's callbacks (sign-in counters, the audit trail) run inside
# VueScaffold.trusted_write { ... }. Code outside requests (the console,
# jobs, seeds) is not restricted.
#
# Writes made with SQL (update_all, delete_all, bulk inserts), counters
# (increment!, decrement!, update_counters) and touch are not checked here:
# the handler only ever assigns a form's own fields (Handler#form_fields),
# never an association writer.
module VueScaffold::WriteGuard
  extend ActiveSupport::Concern

  # Columns the database or Rails maintain themselves.
  MAINTAINED = %w[created_at updated_at lock_version].freeze

  # checked before its before_destroy callbacks; after the row is gone, the
  # system's (VueScaffold::WriteGuard::Persistence#destroy_row)
  def destroy
    after = Thread.current[:vs_after_write]
    VueScaffold::WriteGuard.check!(self, 'delete')
    super
  ensure
    Thread.current[:vs_after_write] = after
  end

  # deleted without callbacks: checked like a destroy
  def delete
    VueScaffold::WriteGuard.check!(self, 'delete')
    super
  end

  # written without callbacks (update_column too): checked like an update,
  # on a copy carrying the new values
  def update_columns(attributes)
    attributes = VueScaffold::SafeHtml.clean_columns(self.class, attributes) # (HTML columns: sanitized, as on save)
    if VueScaffold::WriteGuard.active? && persisted?
      probe = self.class.unscoped.find_by(self.class.primary_key => id_in_database)
      if probe
        attributes.each { |name, value| probe[name] = value if probe.has_attribute?(name) } # (not touch:)
        VueScaffold::WriteGuard.check!(probe, 'update')
      end
    end
    super
  end

  private

  # (save, save!, create, update) the system's trust that the row's write
  # gives its after_ callbacks ends with the save
  def create_or_update(...)
    after = Thread.current[:vs_after_write]
    super
  ensure
    Thread.current[:vs_after_write] = after
    @vs_after_write_owner = nil
  end

  # Prepended to ActiveRecord::Persistence: runs right before the row is
  # written (after every before_ callback and the start of around ones),
  # then gives the after_ callbacks to the system.
  module Persistence
    private

    def _create_record(...) = vs_guarded_write('create') { super }
    # (nothing changed: Rails writes nothing, so nothing is checked; its
    # after_ callbacks then run as the user, nothing having been authorized)
    def _update_record(...)
      return super unless changed?
      vs_guarded_write('update') { super }
    end

    def destroy_row
      result = super
      Thread.current[:vs_after_write] = true if is_a?(VueScaffold::WriteGuard) && VueScaffold::WriteGuard.active?
      result
    end

    def vs_guarded_write(permission)
      return yield unless is_a?(VueScaffold::WriteGuard) && VueScaffold::WriteGuard.active?
      VueScaffold::WriteGuard.check!(self, permission)
      result = yield
      Thread.current[:vs_after_write] = true # (until the save ends: create_or_update)
      @vs_after_write_owner = true           # (its autosaved children: the user's, Autosave)
      result
    end
  end

  # Prepended to ActiveRecord::AutosaveAssociation: the children a save
  # stores with it (has_many / has_one autosave, nested attributes) carry
  # what the user gave: checked as the user's, though Rails saves them in
  # after_ callbacks. Only the trust this record's own write gave is
  # lifted: what the system writes in another record's after_ callbacks,
  # and code in VueScaffold.trusted_write (an import's trees), stay trusted.
  module Autosave
    private

    def save_collection_association(...) = vs_users_children { super }
    def save_has_one_association(...) = vs_users_children { super }

    def vs_users_children
      return yield unless @vs_after_write_owner && Thread.current[:vs_after_write]
      begin
        Thread.current[:vs_after_write] = false
        yield
      ensure
        Thread.current[:vs_after_write] = true
      end
    end
  end

  # Prepended to ActiveRecord::Transactions: after_commit / after_rollback
  # callbacks of a guarded record are the system's.
  module Transactions
    def committed!(...) = is_a?(VueScaffold::WriteGuard) ? VueScaffold.trusted_write { super } : super
    def rolledback!(...) = is_a?(VueScaffold::WriteGuard) ? VueScaffold.trusted_write { super } : super
  end

  # Prepended to has_many / has_one: the children a delete takes with it
  # (dependent: :destroy, :delete_all, :nullify) go with the authorized
  # record. (Not belongs_to: its dependent is the record pointed to, a
  # parent, checked like any other delete.)
  module Dependency
    def handle_dependency = owner.is_a?(VueScaffold::WriteGuard) ? VueScaffold.trusted_write { super } : super
  end

  ActiveRecord::Persistence.prepend(Persistence)
  ActiveRecord::AutosaveAssociation.prepend(Autosave)
  ActiveRecord::Transactions.prepend(Transactions)
  [ ActiveRecord::Associations::HasManyAssociation, ActiveRecord::Associations::HasOneAssociation ].each { |klass| klass.prepend(Dependency) }

  class << self
    # Whether writes are checked now: during a request, outside trusted_write
    # and a written record's after_ callbacks.
    def active? = VueScaffold::RequestContext.active? && !Thread.current[:vs_trusted_write] && !Thread.current[:vs_after_write]

    # Runs a custom action's writes with its declared permission (see above);
    # model nil: records of any model (an import: 'deserialize').
    def with_action_permission(model, permission)
      previous = Thread.current[:vs_write_permission]
      Thread.current[:vs_write_permission] = permission && { model: model, permission: permission.to_s }
      yield
    ensure
      Thread.current[:vs_write_permission] = previous
    end

    def check!(record, permission)
      return unless active?
      user = acting_user(Thread.current[:current_user])
      raise VueScaffold::WriteRefused.new(record, permission) unless allowed?(record, user, permission)
    end

    def allowed?(record, user, permission)
      klass = record.class
      return true if VueScaffold.admin_user?(user)
      return false if VueScaffold.unruled_model?(klass) # no rules: site admins only
      # (a visitor, too: the model's rules, by the Anonymous group's grants)
      (record_allowed?(record, user, permission) || action_allowed?(record, user, permission)) && columns_allowed?(record, user, permission)
    end

    private

    # The user as stored: judged by unsaved changes of its own (its record is
    # the one being written: admin: true), anyone would pass.
    def acting_user(user)
      return user unless user.is_a?(VueScaffold::User)
      simulated = user.simulated_user
      return user unless user.changed? || simulated&.changed?
      stored = VueScaffold::User.unscoped.find_by(id: user.id)
      stored.simulated_user = VueScaffold::User.unscoped.find_by(id: simulated.id) if stored && simulated
      stored
    end

    def record_allowed?(record, user, permission, as: permission)
      return true unless record.respond_to?(:authorized_for?) # its own rules (scaffold :private) without record checks
      return record.authorized_for?(user, as) unless permission == 'update'
      # as it was: the stored row, judged by the model's own rules
      stored = record.class.unscoped.find_by(record.class.primary_key => record.id_in_database)
      return false unless stored&.authorized_for?(user, as)
      # as it will be (the Authorizable default also asks the new parents)
      record.authorized_for?(user, as)
    end

    # the record of a custom action's model, with the action's permission
    def action_allowed?(record, user, permission)
      scope = Thread.current[:vs_write_permission]
      return false unless scope && %w[create update].include?(permission) && (scope[:model].nil? || record.is_a?(scope[:model])) && record.respond_to?(:authorized_for?)
      return false unless record_allowed?(record, user, permission, as: scope[:permission])
      # moving it under another parent is creating it there, whatever the action's permission
      return true unless permission == 'update' && record.respond_to?(:parent_change_pending?) && record.parent_change_pending?
      record.respond_to?(:placement_authorized_for?) && record.placement_authorized_for?(user, 'create')
    end

    def columns_allowed?(record, user, permission)
      changed = (permission == 'delete' ? [] : record.changed) - MAINTAINED - [ record.class.primary_key, VueScaffold::Auditable::COLUMN ]
      # (an association and its foreign key: one column, VueScaffold::Model.column_aliases)
      changed.flat_map { |col| VueScaffold::Model.column_aliases(record.class, col) }.uniq.all? do |col|
        (!record.class.respond_to?(:authorized_column_for?) || record.class.authorized_column_for?(user, permission, col)) &&
          (!record.respond_to?(:authorized_column_for?) || record.authorized_column_for?(user, permission, col)) # (visitors too: the anonymous identity)
      end
    end
  end
end
