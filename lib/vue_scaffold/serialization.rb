require 'zlib'

# Backup and restore of records with everything below them (format version 3), for
# moving data between databases. Driven by the built-in actions Export
# (permission "serialize") and Import (permission "deserialize"); see
# VueScaffold::Serializable for the model API.
#
#   {
#     "format": "vue_scaffold", "version": 3, "model": "Project",
#     "exported_at": "...", "exported_by": "admin", "count": 1, "encrypted": true, "salt": "...",
#     "records": "...encrypted..."   # decrypted: [
#       { "id": "...", "name": "Apollo", ...every column...,
#         "owner_id": { "_ref_": "User", "id": "...", "key": { "login": "alice" } },
#         "_children_": { "tasks": [ { ...a task, with its own _children_... } ] } }
#     ]
#   }
#
# - Columns are kept as they are, ids and timestamps included, except
#   lock_version, authorization_cache_key and the model's
#   serialization_skip_columns.
# - A belongs_to is a reference: the target's model, id, and its unique
#   columns ("key"), so a restore finds it in another database by id or key.
# - Children are every has_many and has_one (not :through, not scoped), all
#   the way down; left out: the audit trail, sessions, and the permission
#   grants on a record (they belong to the destination database), and the
#   model's serialization_skip_associations.
# - Grants are checked on the records exported or imported (the screen's
#   model), not on what is below them: "serialize" on a project exports it
#   with its whole tree, "deserialize" restores that tree. The file is
#   encrypted and signed, so what comes back is exactly what was exported:
#   it can't be read, forged or changed without the key. The models outside
#   the permission framework (VueScaffold::NON_PERMISSIBLES: users, groups,
#   memberships, permissions, ...) and models with no rules are in site
#   admins' exports only, also as a record's children; a record's notes go
#   with it for everyone. An import checks
#   "deserialize" on the file's records only, then restores their trees at
#   raw speed (no grants, validations or cleaning per child).
# - "records" is always encrypted with the configuration setting
#   serialization_encryption_key (AES-256-GCM, key derived with PBKDF2 and a
#   per-file salt; the rest stays readable). An empty key is replaced by a
#   random one at startup; a key shorter than 32 characters (or none) stops
#   every export and import, and can't be saved. Imports take encrypted
#   files only: a file can't be read for its secrets (password digests,
#   tokens) or forged (notes' authors, ids) without the key.
module VueScaffold::Serialization
  FORMAT = 'vue_scaffold'.freeze
  VERSION = 3
  SKIP_COLUMNS = (%w[lock_version authorization_cache_key] + [ VueScaffold::Auditable::COLUMN ]).freeze
  SKIP_MODELS = %w[VueScaffold::Audit VueScaffold::Session].freeze

  class Error < StandardError; end
  # stops a restore at its first problem (everything is rolled back)
  class Abort < StandardError; end

  module_function

  def admin?(user) = user.respond_to?(:admin?) && user.admin?

  def skip_columns(model) = SKIP_COLUMNS + Array(model.try(:serialization_skip_columns)).map(&:to_s)

  # Associations whose records are exported with a record.
  def child_associations(model)
    skipped = Array(model.try(:serialization_skip_associations)).map(&:to_s)
    (model.reflect_on_all_associations(:has_many) + model.reflect_on_all_associations(:has_one)).select do |assoc|
      next false if assoc.options[:through] || assoc.scope || skipped.include?(assoc.name.to_s)
      next false if assoc.name.to_s == 'permissions' && assoc.options[:as] # grants on the record
      klass = assoc.klass rescue nil
      klass && !SKIP_MODELS.include?(klass.name)
    end
  end

  # Unique columns (other than the primary key) identifying `record` in
  # another database, or nil.
  # A model's unique columns (each index's, without the primary key), read
  # from the database once per model (cleared with the configs).
  def unique_indexes(model)
    VueScaffold::Model::UNIQUE_INDEXES.compute_if_absent(model.name) do
      model.connection.indexes(model.table_name).filter_map do |index|
        next unless index.unique && index.where.nil? && index.columns.is_a?(Array)
        columns = index.columns - [ model.primary_key ]
        columns.freeze unless columns.empty?
      end.freeze
    end
  end

  def unique_key(record)
    return nil unless record
    model = record.class
    belongs_to_keys = model.reflect_on_all_associations(:belongs_to).flat_map { |a| [ a.foreign_key.to_s, (a.foreign_type.to_s if a.polymorphic?) ] }.compact
    unique_indexes(model).each do |columns|
      next if (columns & belongs_to_keys).any?
      values = columns.to_h { |c| [ c, record[c] ] }
      return values if values.values.none?(&:nil?)
    end
    nil
  end

  KEY_SETTING = 'serialization_encryption_key'.freeze
  MINIMUM_KEY_LENGTH = 32

  # The key exports are encrypted with (and imports decrypted with). One is
  # made at startup when the setting is empty (ensure_encryption_key!); an
  # empty one, or one shorter than 32 characters, stops every export and
  # import.
  def encryption_key
    key = VueScaffold::Configuration[KEY_SETTING, ''].to_s
    raise Error, I18n.t('serialization.key_too_short', setting: KEY_SETTING, length: MINIMUM_KEY_LENGTH) if key.strip.length < MINIMUM_KEY_LENGTH
    key
  end

  # Stores a random key (SecureRandom.hex(32)) when the setting is empty:
  # the first process to store one wins, the others read it. Written without
  # an audit entry, so the key never shows in the audit trail.
  def ensure_encryption_key!
    VueScaffold::Configuration[KEY_SETTING, ''] # the setting's row
    VueScaffold::Configuration.unscoped.where(name: KEY_SETTING).where("value IS NULL OR value = ''").update_all(value: SecureRandom.hex(32))
    Rails.cache.delete("configurations/#{KEY_SETTING}")
    VueScaffold::Configuration.unscoped.where(name: KEY_SETTING).pick(:value).to_s
  end

  # Whether an import is restoring records now: what it writes was checked
  # when it was first saved (the file is encrypted and signed), so it isn't
  # validated or cleaned again (VueScaffold::SafeHtml).
  def importing? = Thread.current[:vs_importing] == true

  def encryptor(key, salt)
    secret = ActiveSupport::KeyGenerator.new(key, iterations: 100_000, hash_digest_class: OpenSSL::Digest::SHA256).generate_key(salt, 32)
    ActiveSupport::MessageEncryptor.new(secret, cipher: 'aes-256-gcm')
  end

  class Exporter
    def initialize(user)
      @user = user
      @seen = Set.new
    end

    # JSON text of the records of `scope` the user may serialize.
    def export(model, scope)
      raise ArgumentError, "#{scope.klass} records can't be exported as #{model}" unless scope.klass <= model || model <= scope.klass
      records = authorized(model, scope).to_a.filter_map { |record| record_hash(record) }
      document = { 'format' => FORMAT, 'version' => VERSION, 'model' => model.name, 'exported_at' => Time.now.utc.iso8601,
                   'exported_by' => @user.try(:login), 'count' => records.size }
      salt = SecureRandom.hex(16)
      document.merge!('encrypted' => true, 'salt' => salt, 'records' => VueScaffold::Serialization.encryptor(VueScaffold::Serialization.encryption_key, salt).encrypt_and_sign(records.to_json))
      JSON.pretty_generate(document)
    end

    private

    # the models outside the permission framework (VueScaffold::
    # NON_PERMISSIBLES: users, groups, memberships, permissions, notes, ...)
    # are exported by site admins only, with a record too; every other model
    # (the gem's languages, translations and menus included) as the
    # "serialize" permission allows (given, or inherited from a parent with
    # descendants)
    def authorized(model, scope)
      return scope if VueScaffold::Serialization.admin?(@user) || VueScaffold.public_model?(model)
      return scope.none if VueScaffold::NON_PERMISSIBLES.include?(model.name) || VueScaffold.unruled_model?(model)
      # rules of its own without a query: record by record
      return scope.to_a.select { |record| !record.respond_to?(:authorized_for?) || record.authorized_for?(@user, 'serialize') } unless model.respond_to?(:authorized_query)
      query = model.authorized_query(@user, 'serialize')
      VueScaffold.denied_query?(query) ? scope.none : scope.merge(query)
    end

    # Below an exported record its whole tree goes, without checking grants
    # on each child, notes included (they are the record's notes, nothing the
    # platform's security rests on); but the platform's other records (users,
    # groups, memberships, ...: VueScaffold::NON_PERMISSIBLES) and models with
    # no rules only in a site admin's export.
    def child_model_allowed?(model)
      return true if VueScaffold::Serialization.admin?(@user) || model.name == 'VueScaffold::Comment'
      !VueScaffold::NON_PERMISSIBLES.include?(model.name) && !VueScaffold.unruled_model?(model)
    end

    # a belongs_to value: the target's model, id and unique key (each target
    # read once per export: a project's 1000 tasks name it once)
    def reference(target_class, id)
      (@references ||= {})[[ target_class.name, id ]] ||= begin
        target = target_class.unscoped.find_by(target_class.primary_key => id)
        { '_ref_' => target_class.name, 'id' => id, 'key' => VueScaffold::Serialization.unique_key(target) }.compact
      end
    end

    def record_hash(record)
      return nil unless @seen.add?([ record.class.name, record.id ]) # each record once (trees, cycles)
      model = record.class
      skip = VueScaffold::Serialization.skip_columns(model)
      hash = record.attributes.except(*skip).to_h { |column, value| [ column, VueScaffold::Attachments.json_value(model, column, value) ] }
      # its files' names, types and sizes (only those of __vs_data__)
      files = VueScaffold::Attachments.meta_of(record.try(:[], VueScaffold::Auditable::COLUMN), VueScaffold::Attachments.columns(model).keys & hash.keys) if record.has_attribute?(VueScaffold::Auditable::COLUMN)
      hash[VueScaffold::Auditable::COLUMN] = { VueScaffold::Attachments::META => files } if files.present?
      model.reflect_on_all_associations(:belongs_to).each do |assoc|
        fk = assoc.foreign_key.to_s
        next if hash[fk].nil? || skip.include?(fk)
        target_class = assoc.polymorphic? ? record[assoc.foreign_type].to_s.safe_constantize : (assoc.klass rescue nil)
        next unless target_class
        hash[fk] = reference(target_class, hash[fk])
      end
      children = {}
      VueScaffold::Serialization.child_associations(model).each do |assoc|
        next unless child_model_allowed?(assoc.klass)
        scope = assoc.klass.unscoped.where(assoc.foreign_key => record[assoc.active_record_primary_key])
        scope = scope.where(assoc.type => model.polymorphic_name) if assoc.type
        scope = scope.order(:created_at) if assoc.klass.column_names.include?('created_at')
        list = scope.to_a.filter_map { |child| record_hash(child) } # the whole tree (the root was authorized)
        children[assoc.name.to_s] = list if list.any?
      end
      hash['_children_'] = children if children.any?
      hash
    end
  end

  class Importer
    Result = Struct.new(:counts, :errors, keyword_init: true) do
      def ok? = errors.empty?
      def total = counts.values.sum { |c| c[:created] + c[:updated] }
    end

    def initialize(user, overwrite: false)
      @user = user
      @overwrite = overwrite
    end

    # How the file's columns differ from this database's, before anything is
    # restored: [{ model:, added:, removed:, required: }] per model with
    # records in the file (empty: they match). added: columns made since the
    # export (existing rows keep their value, new ones get the default);
    # removed: columns in the file this database no longer has (their values
    # are dropped); required: added ones that are NOT NULL without a default
    # (a recreated record fails). An association the model no longer has is
    # reported as removed too (the import fails on it).
    def schema_changes(model, data)
      seen = Hash.new { |h, k| h[k] = Set.new }
      walk = lambda do |klass, list|
        Array(list).each do |hash|
          next unless hash.is_a?(Hash)
          seen[klass].merge(hash.keys - [ '_children_' ])
          (hash['_children_'] || {}).each do |name, children|
            assoc = klass.reflect_on_association(name.to_sym)
            assoc ? walk.(assoc.klass, children) : seen[klass] << "#{name} (#{I18n.t('serialization.association')})"
          end
        end
      end
      walk.(model, read(model, data))
      seen.filter_map do |klass, keys|
        expected = klass.column_names - VueScaffold::Serialization.skip_columns(klass)
        added = expected - keys.to_a
        removed = keys.to_a - klass.column_names - [ VueScaffold::Auditable::COLUMN ]
        next if added.empty? && removed.empty?
        required = added.select do |name|
          column = klass.columns_hash[name]
          !column.null && column.default.nil? && column.default_function.nil? && name != klass.primary_key
        end
        { model: klass, added: added, removed: removed, required: required }
      end
    end

    # Restores the records of a document into `model` (under `parent`, through
    # its has_many `association`, when given). All or nothing.
    def import(model, data, parent: nil, association: nil)
      @counts = Hash.new { |h, k| h[k] = { created: 0, updated: 0, skipped: 0 } }
      @errors = []
      @imported = {} # [model name, id in the file] => id here
      records = read(model, data)
      link = {}
      if parent && association
        link[association.foreign_key.to_s] = parent[association.active_record_primary_key]
        link[association.type.to_s] = parent.class.polymorphic_name if association.type
      end
      begin
        # a savepoint when called inside a transaction: only the restore is undone
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.no_touching do
            VueScaffold::Audit.set(message: 'import') if defined?(VueScaffold::Audit) && VueScaffold::Audit.respond_to?(:set)
            # the file's records with the import permission (WriteGuard); the
            # trees below them as exported (import_record)
            VueScaffold::WriteGuard.with_action_permission(nil, 'deserialize') do
              importing = Thread.current[:vs_importing]
              Thread.current[:vs_importing] = true
              records.each { |hash| import_record(model, hash, link, root: true) }
            ensure
              Thread.current[:vs_importing] = importing
            end
          end
        end
        reset_sequences
      rescue Abort
        @counts = {} # rolled back: nothing was imported
      end
      Result.new(counts: @counts, errors: @errors)
    rescue Error => e
      Result.new(counts: @counts || {}, errors: [ e.message ])
    end

    private

    # (the records of a file read once per importer: checking its schema,
    # then importing it, decrypts and parses it once)
    def read(model, data)
      return @read[1] if @read && @read[0].equal?(data)
      @read = [ data, read!(model, data) ]
      @read[1]
    end

    def read!(model, data)
      data = data.to_s.b
      data = Zlib.gunzip(data) if data.start_with?("\x1F\x8B".b)
      document = JSON.parse(data.force_encoding('UTF-8')) rescue raise(Error, I18n.t('serialization.json_invalid'))
      raise Error, I18n.t('serialization.json_invalid') unless document.is_a?(Hash) && document['format'] == FORMAT
      raise Error, I18n.t('serialization.version_mismatch', version: document['version']) unless document['version'] == VERSION
      raise Error, I18n.t('serialization.model_mismatch', model: model.model_name.human) unless document['model'] == model.name
      # encrypted files only: one written by hand (or changed) is refused
      raise Error, I18n.t('serialization.not_encrypted') unless document['encrypted'] == true && document['records'].is_a?(String)
      begin
        records = JSON.parse(VueScaffold::Serialization.encryptor(VueScaffold::Serialization.encryption_key, document['salt'].to_s).decrypt_and_verify(document['records']))
      rescue ActiveSupport::MessageEncryptor::InvalidMessage, ActiveSupport::MessageVerifier::InvalidSignature, JSON::ParserError
        raise Error, I18n.t('serialization.encryption_mismatch')
      end
      raise Error, I18n.t('serialization.json_invalid') unless records.is_a?(Array)
      records
    end

    # root: a record of the file (its grants are checked); below it, its tree
    # as exported: the encrypted file guarantees it, and each child lands
    # under the record it is nested in, whatever its file says.
    def import_record(model, hash, link, root: false)
      return unless hash.is_a?(Hash)
      attributes = VueScaffold::Attachments.restore_attributes(model, hash.except('_children_'))
      file_id = attributes[model.primary_key]
      record = existing(model, attributes)
      if record && !@overwrite
        @counts[model.name][:skipped] += 1
      else
        new_record = record.nil?
        if root && record && !allowed?(record)
          return error(model, attributes, I18n.t('serialization.unauthorized'))
        end
        record ||= model.new
        attributes.each do |column, value|
          next unless model.columns_hash.key?(column)
          next if column == model.primary_key && !new_record
          next if column == VueScaffold::Auditable::COLUMN # only its files' entries, below (created_by/updated_by: this import's)
          record[column] = value.is_a?(Hash) && value.key?('_ref_') ? resolve(model, column, value) : value
        end
        imported_files = VueScaffold::Attachments.columns(model).keys & attributes.keys
        then_meta = VueScaffold::Attachments.meta_of(attributes[VueScaffold::Auditable::COLUMN])
        imported_files.each { |col| VueScaffold::Attachments.write_copied_meta(record, col, then_meta[col]) }
        link.each { |column, value| record[column] = value }
        return error(model, attributes, I18n.t('serialization.unauthorized')) if root && (new_record || record.parent_change_pending?) && !placement_allowed?(record)
        begin
          record.skip_callbacks = true if record.respond_to?(:skip_callbacks=)
          root ? record.save!(validate: false) : VueScaffold.trusted_write { record.save!(validate: false) }
        rescue VueScaffold::WriteRefused
          return error(model, attributes, I18n.t('serialization.unauthorized'))
        rescue ActiveRecord::ActiveRecordError => e
          return error(model, attributes, e.message)
        ensure
          record.skip_callbacks = nil if record.respond_to?(:skip_callbacks=)
        end
        @counts[model.name][new_record ? :created : :updated] += 1
      end
      @imported[[ model.name, file_id.to_s ]] = record.id
      (hash['_children_'] || {}).each do |name, list|
        assoc = model.reflect_on_association(name.to_sym)
        error(model, attributes, I18n.t('serialization.unknown_association', name: name)) unless assoc
        child_link = { assoc.foreign_key.to_s => record[assoc.active_record_primary_key] }
        child_link[assoc.type.to_s] = model.polymorphic_name if assoc.type
        Array(list).each { |child| import_record(assoc.klass, child, child_link) }
      end
    end

    # The record this one is in the database already: same id, else same
    # unique columns.
    def existing(model, attributes)
      found = model.unscoped.find_by(model.primary_key => attributes[model.primary_key]) if attributes[model.primary_key]
      return found if found
      unique_keys(model).each do |columns|
        next if columns.any? { |c| !attributes.key?(c) || attributes[c].nil? || attributes[c].is_a?(Hash) }
        found = model.unscoped.find_by(columns.to_h { |c| [ c, attributes[c] ] })
        return found if found
      end
      nil
    end

    # a model's unique columns (single-column indexes and composite ones)
    def unique_keys(model) = VueScaffold::Serialization.unique_indexes(model)

    # The id here of the record a reference names.
    def resolve(model, column, reference)
      target = reference['_ref_'].to_s.safe_constantize
      id = reference['id']
      if target
        mapped = @imported[[ target.name, id.to_s ]]
        return mapped if mapped
        return id if target.unscoped.exists?(target.primary_key => id)
        if reference['key'].is_a?(Hash) && reference['key'].any?
          found = target.unscoped.find_by(reference['key'])
          return found[target.primary_key] if found
        end
      end
      @errors << I18n.t('serialization.reference_missing', model: model.model_name.human, column: column, target: reference['_ref_'], key: (reference['key'] || { 'id' => id }).map { |k, v| "#{k}=#{v}" }.join(', '))
      raise Abort
    end

    def allowed?(record)
      return true if VueScaffold::Serialization.admin?(@user) || !record.respond_to?(:authorized_for?)
      return false if VueScaffold::NON_PERMISSIBLES.include?(record.class.name) && record.class.name != 'VueScaffold::Comment'
      record.authorized_for?(@user, 'deserialize')
    end

    # Whether the user may hold the record where it lands (new or moved).
    def placement_allowed?(record)
      return true if VueScaffold::Serialization.admin?(@user) || !record.respond_to?(:placement_authorized_for?)
      model = record.class
      if VueScaffold::NON_PERMISSIBLES.include?(model.name)
        # comments follow the record they are on; the other platform records: admins only
        return model.name == 'VueScaffold::Comment' && record.commentable.respond_to?(:authorized_for?) && record.commentable.authorized_for?(@user, 'deserialize')
      end
      model.authorized_for?(@user, 'deserialize') && record.placement_authorized_for?(@user, 'deserialize')
    end

    def error(model, attributes, message)
      label = attributes['name'] || attributes['login'] || attributes['title'] || attributes[model.primary_key]
      @errors << "#{model.model_name.human} #{label}: #{message}"
      raise Abort
    end

    def reset_sequences
      @counts.each_key do |name|
        model = name.safe_constantize
        model.connection.reset_pk_sequence!(model.table_name) if model && model.columns_hash[model.primary_key]&.type == :integer
      end
    end
  end
end
