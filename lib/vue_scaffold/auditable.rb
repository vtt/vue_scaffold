# Records every create, update and delete of the model in admin.audits, and
# who created and last updated each record. Those two are kept on the record
# itself, in the gem's own jsonb column __vs_data__ (so lists show them without
# reading audits). The gem adds the column to the table when it is missing (at
# boot for every audited model, and when a model loads or calls
# scaffold :auditing), so the host app needs no particular column.
module VueScaffold::Auditable
  extend ActiveSupport::Concern

  COLUMN = '__vs_data__'

  included do
    cattr_accessor :audit_config
    has_many :audits, as: :item, class_name: 'VueScaffold::Audit', inverse_of: :item, primary_key: (VueScaffold::Auditable.column?(self, 'uuid') ? :uuid : :id)
    around_create :audit_create
    around_update :audit_update
    before_destroy :audit_destroy, prepend: true
    VueScaffold::Auditable.ensure_column(self)
  end

  # Whether the model's table has the column, without failing when there is no
  # table (or database) yet: models load at boot, before a first db:migrate.
  def self.column?(model, name)
    model.table_exists? && model.columns_hash.key?(name)
  rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
    false
  end

  # Adds __vs_data__ to the model's table if missing (instant: a constant
  # default needs no rewrite; IF NOT EXISTS: processes booting together).
  # Quietly skipped without a database or before the table exists.
  def self.ensure_column(model)
    return if model.abstract_class? || !model.table_exists?
    return if model.columns_hash.key?(COLUMN)
    model.connection.execute("ALTER TABLE #{model.quoted_table_name} ADD COLUMN IF NOT EXISTS #{model.connection.quote_column_name(COLUMN)} jsonb NOT NULL DEFAULT '{}'")
    model.reset_column_information
  rescue ActiveRecord::NoDatabaseError
    nil # no database yet (bin/rails db:create, a new app)
  rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid => e
    VueScaffold.debug("#{COLUMN} for #{model.name}: #{e.message}")
  end

  # At boot: every audited model, and every model with a file column (its
  # files' names, types and sizes: VueScaffold::Attachments). app/models is
  # loaded first when not eager loaded.
  def self.ensure_columns!
    Rails.autoloaders.main.eager_load_dir(Rails.root.join('app/models').to_s) if !Rails.application.config.eager_load && Rails.root.join('app/models').exist?
    ActiveRecord::Base.descendants.select { |model| model.include?(self) || (model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded? && !model.abstract_class? && VueScaffold::Attachments.any?(model)) }.each { |model| ensure_column(model) }
  rescue ActiveRecord::NoDatabaseError
    nil # no database yet
  rescue ActiveRecord::ConnectionNotEstablished => e
    VueScaffold.debug("#{COLUMN}: #{e.message}")
  end

  # Removes secrets (vs_config secrets:) from entries recorded before they
  # were declared: the row loses the column, the changes keep only that it
  # changed. Run once after declaring a secret, e.g. from a data migration:
  #   VueScaffold::Auditable.scrub_secrets!            # every audited model
  #   VueScaffold::Auditable.scrub_secrets!(User)      # one model
  # Returns { 'User' => entries changed, ... }.
  def self.scrub_secrets!(models = nil)
    models ||= VueScaffold::Paths.registry.values.select { |m| m.include?(VueScaffold::Auditable) }
    marker = VueScaffold::Audit.connection.quote([ SECRET, SECRET ].to_json)
    Array(models).each_with_object({}) do |model, counts|
      columns = model.vs_secret_columns
      next if columns.empty?
      counts[model.name] = columns.sum do |column|
        key = VueScaffold::Audit.connection.quote(column)
        VueScaffold::Audit.unscoped.where(item_type: model.name)
             .where("jsonb_exists(data -> 'attributes', #{key}) OR (data -> 'changes' -> #{key}) IS DISTINCT FROM #{marker}::jsonb AND jsonb_exists(data -> 'changes', #{key})")
             .update_all(<<~SQL.squish)
               data = CASE WHEN jsonb_exists(data -> 'changes', #{key})
                 THEN jsonb_set(data #- ARRAY['attributes', #{key}], ARRAY['changes', #{key}], #{marker}::jsonb)
                 ELSE data #- ARRAY['attributes', #{key}] END
             SQL
      end
    end
  end

  def created_by
    vs_audit_value('created_by')
  end

  def updated_by
    vs_audit_value('updated_by') || created_by
  end

  # Shown in place of a secret's values in an entry's changes: the trail
  # says the secret changed, never what it was or became.
  SECRET = '[secret]'

  # The row as the audit trail keeps it: without the model's secret columns
  # (vs_config secrets:), bytea values in base64 (VueScaffold::Attachments).
  def vs_audit_attributes
    secrets = vs_audit_secrets
    values = secrets.empty? ? attributes : attributes.except(*secrets)
    values.to_h { |column, value| [ column, vs_audit_value_of(column, value) ] } # (bytea, ranges; no link secrets)
  end

  def vs_audit_changes
    secrets = vs_audit_secrets
    changes.to_h do |column, values|
      secrets.include?(column) ? [ column, [ SECRET, SECRET ] ] : [ column, values.map { |v| vs_audit_value_of(column, v) } ]
    end
  end

  private

  # a value as the trail keeps it: JSON-safe (bytea, ranges), and the
  # files' public link secrets left out of __vs_data__
  def vs_audit_value_of(column, value)
    if column == COLUMN && value.is_a?(Hash) && value[VueScaffold::Attachments::META].is_a?(Hash)
      return value.merge(VueScaffold::Attachments::META => VueScaffold::Attachments.meta_of(value))
    end
    VueScaffold::Attachments.json_value(self.class, column, value)
  end

  def vs_audit_secrets = self.class.respond_to?(:vs_secret_columns) ? self.class.vs_secret_columns : []


  def vs_audit_value(key)
    self[COLUMN][key] if has_attribute?(COLUMN) && self[COLUMN].is_a?(Hash)
  end

  def vs_audit_write(key, value)
    return unless has_attribute?(COLUMN)
    self[COLUMN] = (self[COLUMN] || {}).merge(key => value)
  end

  def audit_create
    vs_audit_write('created_by', VueScaffold::Audit.data[:operator] || VueScaffold::Audit.data[:user_login]) unless VueScaffold::Audit.data[:disabled]
    yield
    VueScaffold::Audit.generate(event: 'created', item_type: self.class.name, item_id: self.id, object_data: { attributes: vs_audit_attributes }) unless VueScaffold::Audit.data[:disabled]
  end

  def audit_update
    return unless self.changed?
    unless VueScaffold::Audit.data[:disabled]
      restoring = VueScaffold::Audit.data[:restoring]
      restored_from = restoring[:audit_id] if restoring && restoring[:item] == [ self.class.name, self.id ]
      audit = VueScaffold::Audit.generate(event: restored_from ? 'restored' : 'updated', item_type: self.class.name, item_id: self.id,
                             object_data: { attributes: vs_audit_attributes, changes: vs_audit_changes },
                             meta: restored_from && { 'restored_from' => restored_from })
      vs_audit_write('updated_by', audit.operator)
    end
    yield
  end

  def audit_destroy
    unless VueScaffold::Audit.data[:disabled]
      @audit_creates = []
      @audit_destroys = {}
      @audit_destroy_records = []
      audit_destroy_helper(self)
      if (refused = audit_destroy_refused)
        errors.add(:base, I18n.t('scaffold.errors.cascade_delete_denied', label: VueScaffold.refusal_label(refused, Thread.current[:current_user]), default: "Deleting it would also delete %{label}, which you may not delete"))
        throw :abort
      end
      @audit_destroys.each do |k,v|
        delete_ids = v.delete_if { |id| id == self.id && k == self.class.name }
        k.constantize.where(id: delete_ids).delete_all if delete_ids.count > 0
      end
      VueScaffold::Audit.import(@audit_creates, ignore: true, validate: false, timestamps: false)
    end
  end

  def audit_destroy_helper(record, parent_id = nil)
    @audit_destroys[record.class.name] ||= []
    return if @audit_destroys[record.class.name].include?(record.id)
    @audit_destroys[record.class.name] << record.id
    @audit_destroy_records << record unless record.equal?(self)
    audit = VueScaffold::Audit.generate(event: 'deleted', item_type: record.class.name, item_id: record.id, parent_id: parent_id, object_data: { attributes: record.vs_audit_attributes }, persisted: false)
    @audit_creates << audit
    record.class.reflect_on_all_associations.each do |assoc|
      next unless ['ActiveRecord::Reflection::HasOneReflection', 'ActiveRecord::Reflection::HasManyReflection'].include?(assoc.class.name)
      next unless assoc.klass.respond_to?(:audit_config)
      # next if assoc.inverse_of.try(:options).try(:[], :optional)
      relation = record.send(assoc.name)
      next if relation.nil? || assoc.options.key?(:through) || assoc.scope || assoc.name == :audits
      if relation.class.name == 'ActiveRecord::Associations::CollectionProxy' # has_many
        relation.each { |r| audit_destroy_helper(r, audit.id) }
      else # has_one
        audit_destroy_helper(relation, audit.id)
      end
    end
  end

  # In a request: the first record deleted along with this one that the user
  # may not delete (its model's own rules; models without rules: site admins
  # only, as VueScaffold::WriteGuard), or nil.
  # Deleting a record deletes the audited records below it, so each of them
  # must be the user's to delete too. Code outside requests is not restricted.
  def audit_destroy_refused
    return unless VueScaffold::RequestContext.active?
    user = Thread.current[:current_user]
    return if user.respond_to?(:admin?) && (user.simulated_user || user).admin?
    # one query per model (constraints: the ids of its records here)
    ids = @audit_destroy_records.group_by(&:class).transform_values { |list| list.map(&:id) }
    @audit_destroy_records.find do |record|
      next true if VueScaffold.unruled_model?(record.class)
      next false unless record.respond_to?(:authorized_for?)
      !record.authorized_for?(user, 'delete', constraints: ids[record.class])
    end
  end
end
