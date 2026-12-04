# Every record a request or socket command writes is authorized for the
# person signed in, whatever code writes it (an action, a column hook, a
# custom action). What that record's own callbacks write in turn (an
# after_create making its group, dependent records, autosaved associations)
# is the system's: not checked again. Before the record is written:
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
# Writes made with SQL (update_all, delete_all) skip model callbacks, so
# they are not checked here: the handler only ever assigns a form's own
# fields (Handler#form_fields), never an association writer.
module VueScaffold::WriteGuard
  extend ActiveSupport::Concern

  # Columns the database or Rails maintain themselves.
  MAINTAINED = %w[created_at updated_at lock_version].freeze

  def destroy
    VueScaffold::WriteGuard.check!(self, 'delete')
    VueScaffold.trusted_write { super }
  end

  private

  # (save, save!, create, update: before the save callbacks, which then run
  # as the system's)
  def create_or_update(...)
    return super unless VueScaffold::WriteGuard.active?
    VueScaffold::WriteGuard.check!(self, new_record? ? 'create' : 'update')
    VueScaffold.trusted_write { super }
  end

  class << self
    # Whether writes are checked now: during a request, outside trusted_write.
    def active? = VueScaffold::RequestContext.active? && !Thread.current[:vs_trusted_write]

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
      return true if VueScaffold.public_model?(klass)
      return true if VueScaffold.admin_user?(user)
      return false if VueScaffold.unruled_model?(klass) # no rules: site admins only
      # (a visitor, too, as the model's rules decide: notes on a public record)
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
      record_allowed?(record, user, permission, as: scope[:permission])
    end

    def columns_allowed?(record, user, permission)
      changed = (permission == 'delete' ? [] : record.changed) - MAINTAINED - [ record.class.primary_key, VueScaffold::Auditable::COLUMN ]
      changed.all? do |col|
        (!record.class.respond_to?(:authorized_column_for?) || record.class.authorized_column_for?(user, permission, col)) &&
          (!user || !record.respond_to?(:authorized_column_for?) || record.authorized_column_for?(user, permission, col)) # (visitors: the model's rules)
      end
    end
  end
end
