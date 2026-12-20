# Records every create, update and delete of the model in admin.audits, and
# who created and last updated each record. Those two are kept on the record
# itself, in the gem's own jsonb column __vs_data__ (so lists show them without
# reading audits). The gem adds the column to the table when it is missing (at
# boot for every audited model, and when a model loads or calls
# scaffold :auditing), so the host app needs no particular column.
module VueScaffold::Auditable
  extend ActiveSupport::Concern

  COLUMN = '__vs_data__'

  class_methods do
    # The item types a record's history is recorded under: its class's name;
    # a model whose rows change class (one table, a class per kind) names
    # every class a row has been, so its history stays whole without an
    # entry ever being rewritten (an audit says what the record was then)
    def vs_audit_item_types = [ name ]

    # Columns whose changes alone are nothing to record: bookkeeping a job
    # writes over and over (a sync's synced_at). A save changing only these
    # writes them, but makes no audit entry and leaves updated_at as it is;
    # with another change, the entry leaves them out.
    def vs_untracked_columns = []
  end

  included do
    cattr_accessor :audit_config
    # its history: the entries of its item types (vs_audit_item_types: its
    # own name, or the names its rows have been recorded under)
    audited = self
    has_many :audits, -> { unscope(where: :item_type).where(item_type: audited.vs_audit_item_types) }, as: :item, class_name: 'VueScaffold::Audit', inverse_of: :item,
                                                                                                         primary_key: (VueScaffold::Auditable.column?(self, 'uuid') ? :uuid : :id)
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
    untracked = self.class.vs_untracked_columns.map(&:to_s)
    changes.except(*untracked).to_h do |column, values|
      secrets.include?(column) ? [ column, [ SECRET, SECRET ] ] : [ column, values.map { |v| vs_audit_value_of(column, v) } ]
    end
  end

  # the changes worth recording: all but the untracked columns' (and the
  # timestamps they'd have moved)
  def vs_tracked_changes
    untracked = self.class.vs_untracked_columns.map(&:to_s)
    untracked.empty? ? changes : changes.except(*untracked, *self.class.timestamp_attributes_for_update_in_model)
  end

  private

  # (Rails' own: updated_at moved by a save) not when only untracked columns
  # change: a sync that found nothing new leaves the record's time alone
  def should_record_timestamps?
    untracked = self.class.vs_untracked_columns.map(&:to_s)
    return super if untracked.empty? || new_record?
    super && (changes_to_save.keys - untracked).any?
  end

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
    return yield if vs_tracked_changes.empty? # (only bookkeeping: written, never recorded)
    unless VueScaffold::Audit.data[:disabled]
      restoring = VueScaffold::Audit.data[:restoring]
      restored_from = restoring[:audit_id] if restoring && restoring[:item] == [ self.class.name, self.id ]
      meta = restored_from && { 'restored_from' => restored_from }
      # a secret changed (its values never shown): said, unless the code
      # changing it gave its own reason (Audit.set(message:))
      secrets = vs_audit_secrets & changes.keys
      if secrets.any? && VueScaffold::Audit.data[:message].nil?
        message = 'secret_changed'
        meta = (meta || {}).merge('secrets' => secrets.map { |column| self.class.human_attribute_name(column) }.join(', '))
      end
      audit = VueScaffold::Audit.generate(event: restored_from ? 'restored' : 'updated', item_type: self.class.name, item_id: self.id,
                             object_data: { attributes: vs_audit_attributes, changes: vs_audit_changes }, meta:, message:)
      vs_audit_write('updated_by', audit.operator)
    end
    yield
  end

  # What deleting a record does to an association's children: its dependent:
  # (Rails runs it), or else what the database's foreign key does (ON DELETE
  # CASCADE: :database_cascade, the children deleted with it whatever Rails
  # declares; SET NULL, RESTRICT, none: the database's to do, nil here).
  def self.dependent_of(assoc)
    return assoc.options[:dependent] if assoc.options[:dependent]
    return nil if assoc.options[:as] || assoc.options[:through] || !%i[has_many has_one].include?(assoc.macro) # (polymorphic: no foreign key)
    child = assoc.klass
    keys = VueScaffold::Model::FOREIGN_KEYS.compute_if_absent(child.table_name) { child.connection.foreign_keys(child.table_name).freeze }
    table = ->(name) { name.to_s.split('.').last }
    key = keys.find do |fk|
      fk.column.to_s == assoc.foreign_key.to_s && table.(fk.to_table) == table.(assoc.active_record.table_name) && fk.primary_key.to_s == assoc.active_record_primary_key.to_s
    end
    key&.on_delete == :cascade ? :database_cascade : nil
  rescue NameError, ActiveRecord::StatementInvalid
    nil
  end

  # The dependents a delete takes along (Rails' :destroy / :delete_all, the
  # database's cascade), and whether the gem keeps them in the record's
  # recycle-bin tree: those of an audited model, through no other association.
  CASCADING = %i[destroy destroy_async delete_all database_cascade].freeze

  # Whether a record is a grant on one of `records` ([polymorphic name, id]
  # pairs): a record's explicit grants go with it and come back with it,
  # whoever deletes or recovers it (they grant nothing while it's gone, and
  # come back as they were; VueScaffold::Delegation caps them on recovery).
  def self.grant_on?(record, records)
    record.is_a?(VueScaffold::Permission) && record.item_id.present? && records.include?([ record.item_type.to_s, record.item_id.to_s ])
  end

  def self.cascades?(assoc)
    %i[has_many has_one].include?(assoc.macro) && !assoc.options[:through] && assoc.name != :audits &&
      CASCADING.include?(dependent_of(assoc)) && assoc.klass.respond_to?(:audit_config)
  rescue NameError
    false
  end

  # Deleting a record does what its associations declare (dependent:), all
  # the way down, as Rails would: :destroy and :delete_all children go with
  # it (audited ones kept with it in the recycle bin), :nullify ones lose
  # the link, :restrict_with_error / :restrict_with_exception ones refuse the
  # delete. Without dependent:, the database's foreign key decides: ON
  # DELETE CASCADE children go with it too (audited, kept, checked: never
  # lost unrecorded), the others are the database's (SET NULL, RESTRICT).
  # The audited children are deleted here, in one statement per model,
  # after checking the user may delete each.
  def audit_destroy
    unless VueScaffold::Audit.data[:disabled]
      @audit_creates = []
      @audit_destroys = {}
      @audit_destroy_records = []
      @audit_dependents = [] # what goes before the audited rows are deleted: [:destroy, record] / [:delete_all | :nullify, scope, assoc]
      @audit_restricted = nil
      audit_destroy_helper(self)
      if @audit_restricted
        errors.add(:base, @audit_restricted)
        throw :abort
      end
      if (refused = audit_destroy_refused)
        errors.add(:base, I18n.t('scaffold.errors.cascade_delete_denied', label: VueScaffold.refusal_label(refused, Thread.current[:current_user]), default: "Deleting it would also delete %{label}, which you may not delete"))
        throw :abort
      end
      VueScaffold.trusted_write do # (what the app declared goes with the authorized record, as Rails' own dependents)
        @audit_dependents.each do |how, target, assoc|
          case how
          when :destroy # (destroyed by its parent's association, as Rails' own dependents are: destroyed_by_association set, for the child's callbacks)
            target.destroyed_by_association = assoc
            target.destroy!
          when :delete_all then target.delete_all
          when :nullify then target.update_all({ assoc.foreign_key => nil }.merge(assoc.type ? { assoc.type => nil } : {}))
          end
        end
      end
      @audit_destroys.to_a.reverse_each do |k, v| # (the deepest first: foreign keys that restrict)
        delete_ids = v.reject { |id| id == self.id && k == self.class.name }
        k.constantize.unscoped.where(id: delete_ids).delete_all if delete_ids.any?
      end
      # the record's own children are gone: Rails' dependent callbacks, next,
      # find none left
      self.class.reflect_on_all_associations.each do |assoc|
        next unless VueScaffold::Auditable.cascades?(assoc)
        association(assoc.name).target = (assoc.collection? ? [] : nil)
      end
      VueScaffold::Audit.import(@audit_creates, ignore: true, validate: false, timestamps: false)
    end
  end

  def audit_destroy_helper(record, parent_id = nil)
    @audit_destroys[record.class.name] ||= []
    return if @audit_destroys[record.class.name].include?(record.id)
    @audit_destroys[record.class.name] << record.id
    @audit_destroy_records << record unless record.equal?(self)
    meta = VueScaffold::Delegation.deleted_meta(record) if record.is_a?(VueScaffold::Permission) # (covered by its parent group then: VueScaffold::Delegation)
    audit = VueScaffold::Audit.generate(event: 'deleted', item_type: record.class.name, item_id: record.id, parent_id: parent_id, object_data: { attributes: record.vs_audit_attributes }, meta: meta, persisted: false)
    @audit_creates << audit
    return if @audit_delete_all_level # (deleted without callbacks, as Rails' delete_all: its own dependents aren't run)
    record.class.reflect_on_all_associations.each do |assoc|
      next unless %i[has_many has_one].include?(assoc.macro)
      next if assoc.options[:through] || assoc.name == :audits # (a :through's dependents are its join model's)
      dependent = VueScaffold::Auditable.dependent_of(assoc)
      next if dependent.nil?
      own = record.equal?(self) # (Rails runs the record's own non-audited dependents itself, next)
      case dependent
      when :restrict_with_error, :restrict_with_exception
        next unless record.association(assoc.name).scope.exists?
        message = I18n.t("activerecord.errors.messages.restrict_dependent_destroy.#{assoc.macro}", record: record.class.human_attribute_name(assoc.name).downcase)
        @audit_restricted ||= own ? message : "#{VueScaffold.refusal_label(record, Thread.current[:current_user])}: #{message}"
      when :nullify
        @audit_dependents << [ :nullify, record.association(assoc.name).scope, assoc ] unless own
      when *CASCADING
        if VueScaffold::Auditable.cascades?(assoc)
          children = assoc.collection? ? record.public_send(assoc.name).to_a : [ record.public_send(assoc.name) ].compact
          nested = dependent == :delete_all
          children.each do |child|
            @audit_delete_all_level = nested
            audit_destroy_helper(child, audit.id)
          ensure
            @audit_delete_all_level = false
          end
        elsif !own && dependent != :database_cascade # (the database's: it deletes them)
          if dependent == :delete_all then @audit_dependents << [ :delete_all, record.association(assoc.name).scope, assoc ]
          else (assoc.collection? ? record.public_send(assoc.name).to_a : [ record.public_send(assoc.name) ].compact).each { |child| @audit_dependents << [ :destroy, child, assoc ] }
          end
        end
      end
    end
  end

  # In a request: the first record deleted along with this one that the user
  # may not delete (its model's own rules), or nil. Deleting a record deletes
  # the audited records its associations declare (dependent:), so each of
  # them must be the user's to delete too. Models without record rules
  # (:private) answer for themselves: what the app declared goes. Code
  # outside requests is not restricted.
  def audit_destroy_refused
    return unless VueScaffold::RequestContext.active?
    user = Thread.current[:current_user]
    return if user.respond_to?(:admin?) && (user.simulated_user || user).admin?
    # one query per model (constraints: the ids of its records here)
    ids = @audit_destroy_records.group_by(&:class).transform_values { |list| list.map(&:id) }
    deleted = ([ self ] + @audit_destroy_records).to_set { |record| [ record.class.polymorphic_name, record.id.to_s ] }
    @audit_destroy_records.find do |record|
      next false if VueScaffold::Auditable.grant_on?(record, deleted) # (the grants on a record deleted: part of it, back with it)
      next false unless record.respond_to?(:authorized_for?) # (no rules of its own, :private: the app's responsibility)
      !record.authorized_for?(user, 'delete', constraints: ids[record.class])
    end
  end
end
