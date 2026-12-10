require 'zlib'

# Backup and restore of records with everything below them (format version 1), for
# moving data between databases. Driven by the built-in actions Export
# (permission "serialize") and Import (permission "deserialize"); see
# VueScaffold::Serializable for the model API.
#
# A file is lines, read and written one at a time, whatever its size:
#
#   {"format":"vue_scaffold","version":1,"model":"Project","file":"<id>","salt":"...","check":"...",
#    "exported_at":"...","exported_by":"admin","compression":"deflate"}
#   <chunk 0>   { "schema": { "Project": { "columns": [...], "associations": [...] }, "Task": {...} } }
#   <chunk 1>   { "records": [ ...up to CHUNK_SIZE records... ] }
#   ...
#   <chunk n>   { "end": { "chunks": n - 1, "records": 123456 } }
#
# Every chunk is deflated, then encrypted and signed (AES-256-GCM, a key
# derived from the serialization_encryption_key setting with PBKDF2 and the
# file's salt, its own IV), with the file id and its number bound in: a
# chunk can't be read, changed, moved or taken from another file without
# the key, and a file cut short has no end. Records are flat, parents before
# their children:
#
#   { "_model": "Project", "id": "...", "name": "Apollo", ...every column...,
#     "owner_id": { "_ref_": "User", "id": "...", "key": { "login": "alice" } } }
#   { "_model": "Task", "_parent": { "model": "Project", "id": "...", "association": "tasks" }, ... }
#
# - Columns are kept as they are, ids and timestamps included, except
#   lock_version, authorization_cache_key and the model's
#   serialization_skip_columns.
# - A belongs_to is a reference: the target's model, id, and its unique
#   columns ("key"), so a restore finds it in another database by id or key.
# - Children are every has_many and has_one (not :through, not scoped), all
#   the way down; left out, by the associated model whatever the
#   association's name or keys: the audit trail, sessions, and permission
#   grants (they belong to the destination database; a group's own grants
#   travel with it), the platform's records below an app's record (users,
#   groups, memberships: exported from their own screens only), and the
#   model's serialization_skip_associations. An import takes children only
#   through those same associations: a file holding others is refused.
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
# - The chunks are always encrypted with the configuration setting
#   serialization_encryption_key (the header stays readable). An empty key
#   is replaced by a random one at startup; a key shorter than 32
#   characters (or none) stops every export and import, and can't be saved.
#   Imports take encrypted files only: a file can't be read for its secrets
#   (password digests, tokens) or forged (notes' authors, ids) without the
#   key.
# - Export streams the file while it reads the database; an import runs as
#   a background job (VueScaffold::ImportJob) reading the uploaded file from
#   disk, its progress and result sent to the user's socket. Memory holds a
#   chunk at a time.
module VueScaffold::Serialization
  FORMAT = 'vue_scaffold'.freeze
  VERSION = 1
  CHUNK_SIZE = 1000 # records per chunk, at most
  CHUNK_BYTES = 8 * 1024 * 1024 # a chunk's records' JSON, about (one bigger record: a chunk of its own)
  HEAD_LIMIT = 5 * 1024 * 1024 # the header and the schema chunk: what the upload request reads, at most
  SKIP_COLUMNS = (%w[lock_version authorization_cache_key] + [ VueScaffold::Auditable::COLUMN ]).freeze
  SKIP_MODELS = %w[VueScaffold::Audit VueScaffold::Session].freeze
  # the platform's own records: exported and imported from their own screens
  # only (site admins), never as the tree of an app's record
  PLATFORM_MODELS = (VueScaffold::NON_PERMISSIBLES - SKIP_MODELS - %w[VueScaffold::Comment]).freeze
  ENTRY_KEYS = %w[_model _parent].freeze

  class Error < StandardError; end
  # stops a restore at its first problem (everything is rolled back)
  class Abort < StandardError; end

  module_function

  def admin?(user) = user.respond_to?(:admin?) && user.admin?

  def skip_columns(model) = SKIP_COLUMNS + Array(model.try(:serialization_skip_columns)).map(&:to_s)

  # the columns an export writes for a model
  def exported_columns(model) = model.column_names - skip_columns(model)

  # Associations whose records are exported with a record.
  def child_associations(model)
    skipped = Array(model.try(:serialization_skip_associations)).map(&:to_s)
    (model.reflect_on_all_associations(:has_many) + model.reflect_on_all_associations(:has_one)).select do |assoc|
      next false if assoc.options[:through] || assoc.scope || skipped.include?(assoc.name.to_s)
      klass = assoc.klass rescue nil
      next false unless klass && !SKIP_MODELS.include?(klass.name)
      # an app's record never takes the platform's records along (users,
      # groups, memberships, grants), whatever the association: an old file
      # would restore them (a user's admin flag, password); the platform's
      # trees go from the platform's own screens
      next false if PLATFORM_MODELS.include?(klass.name) && !PLATFORM_MODELS.include?(model.name)
      # grants: only a group's own (they are the group); grants on a record,
      # under any association name or key, belong to the destination database
      klass.name != 'VueScaffold::Permission' || model.name == 'VueScaffold::Group'
    end
  end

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

  # Unique columns (other than the primary key) identifying `record` in
  # another database, or nil.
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

  # the file's chunk key: the setting's key stretched with the file's salt
  def chunk_key(salt) = ActiveSupport::KeyGenerator.new(encryption_key, iterations: 100_000, hash_digest_class: OpenSSL::Digest::SHA256).generate_key(salt.to_s, 32)

  # The header's key check: the file id signed with its chunk key. An
  # import that matches it has the right key, so a chunk that fails to open
  # was changed, not encrypted with another key. (It reveals nothing of the
  # key.)
  def key_check(key, file_id) = Base64.strict_encode64(OpenSSL::HMAC.digest('SHA256', key, "#{FORMAT}:#{file_id}"))

  # A chunk as a line: its payload deflated, encrypted and signed with the
  # file id and its number bound in (moved or taken from another file, it
  # fails to open).
  # (payload: a Hash, or its JSON already)
  def seal_chunk(key, file_id, index, payload)
    cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
    cipher.key = key
    iv = cipher.random_iv
    cipher.auth_data = "#{file_id}:#{index}"
    body = cipher.update(Zlib::Deflate.deflate(payload.is_a?(String) ? payload : payload.to_json)) + cipher.final
    Base64.strict_encode64(iv + body + cipher.auth_tag)
  end

  # A record chunk's line, at most: the serialization_chunk_limit setting
  # (MB; 128 by default), the same for export (a bigger record is refused,
  # named) and import (a longer line isn't an export's), so whatever the gem
  # writes, it can read. An import holds 4-5 times this while it opens a chunk.
  def chunk_limit = [ VueScaffold::Configuration.int('serialization_chunk_limit', 128), 1 ].max * 1024 * 1024

  # records' JSON per chunk, about: 8 MB, or half the chunk limit when it's set lower
  def chunk_bytes = [ CHUNK_BYTES, chunk_limit / 2 ].min

  def open_chunk(key, file_id, index, line)
    raw = Base64.strict_decode64(line.to_s.strip)
    raise ArgumentError if raw.bytesize < 28
    cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
    cipher.key = key
    cipher.iv = raw.byteslice(0, 12)
    cipher.auth_tag = raw.byteslice(-16, 16)
    cipher.auth_data = "#{file_id}:#{index}"
    JSON.parse(Zlib::Inflate.inflate(cipher.update(raw.byteslice(12, raw.bytesize - 28)) + cipher.final))
  rescue ArgumentError, OpenSSL::Cipher::CipherError, Zlib::Error, JSON::ParserError
    raise Error, I18n.t('serialization.encryption_mismatch')
  end

  class Exporter
    # progress: called as chunks are written, with the records so far
    def initialize(user, progress: nil)
      @user = user
      @progress = progress
    end

    # The file, line by line (yields each with its newline), as it reads the
    # records of `scope` the user may serialize, each with its tree.
    def each_line(model, scope)
      raise ArgumentError, "#{scope.klass} records can't be exported as #{model}" unless scope.klass <= model || model <= scope.klass
      salt = SecureRandom.hex(16)
      @file_id = SecureRandom.hex(16)
      @key = VueScaffold::Serialization.chunk_key(salt)
      @out = ->(line) { yield "#{line}\n" }
      @buffer = []
      @buffer_labels = []
      @buffer_bytes = 0
      @index = 0
      @records = 0
      @references = {}
      @plans = {}
      @chunk_bytes = VueScaffold::Serialization.chunk_bytes # (a setting: read once, not for each record)
      @out.({ 'format' => FORMAT, 'version' => VERSION, 'model' => model.name, 'file' => @file_id, 'salt' => salt, 'check' => VueScaffold::Serialization.key_check(@key, @file_id),
              'exported_at' => Time.now.utc.iso8601, 'exported_by' => @user.try(:login), 'compression' => 'deflate' }.to_json)
      chunk('schema' => schema(model))
      each_batch(authorized(model, scope)) { |records| emit_batch(records, nil, []) }
      flush
      chunk('end' => { 'chunks' => @index - 1, 'records' => @records })
    end

    # the whole file as a string (small exports, tests)
    def export(model, scope)
      out = +''
      each_line(model, scope) { |line| out << line }
      out
    end

    private

    def chunk(payload)
      line = VueScaffold::Serialization.seal_chunk(@key, @file_id, @index, payload)
      yield line if block_given? # (a check on the line before it's written)
      @out.(line)
      @index += 1
    end

    def flush
      return if @buffer.empty?
      chunk(%({"records":[#{@buffer.join(',')}]})) do |line| # (each record's JSON, made once)
        limit = VueScaffold::Serialization.chunk_limit
        if line.bytesize > limit # (only a record that is too big alone gets here: a chunk of its own)
          raise Error, I18n.t('serialization.too_large', record: label_of(*@buffer_labels.first), size: (line.bytesize / 1_048_576.0).ceil, limit: limit / 1_048_576)
        end
      end
      @buffer = []
      @buffer_labels = []
      @buffer_bytes = 0
      @progress&.call(@records)
    end

    # the records of a scope, a batch at a time (an Array: rules of its own,
    # already read)
    def each_batch(scope, &block)
      return scope.each_slice(CHUNK_SIZE, &block) if scope.is_a?(Array)
      scope.find_in_batches(batch_size: CHUNK_SIZE, &block)
    end

    # what a too-large record is called in the error (worked out then only:
    # a label can read other records, a query or two each)
    def label_of(klass, id)
      record = klass.unscoped.find_by(klass.primary_key => id)
      "#{klass.model_name.human} '#{record.try(:to_label) || id}'"
    end

    # the columns and associations of every model the tree may hold
    def schema(model, result = {})
      return result if result.key?(model.name)
      result[model.name] = { 'columns' => VueScaffold::Serialization.exported_columns(model), 'associations' => [] }
      VueScaffold::Serialization.child_associations(model).each do |assoc|
        next unless child_model_allowed?(assoc.klass)
        result[model.name]['associations'] << assoc.name.to_s
        schema(assoc.klass, result)
      end
      result
    end

    # Records side by side (siblings, a batch of them), each then its tree
    # (each record once on its own branch: a cycle stops). Which of them
    # have children is asked for them all, one query an association (never
    # one a record: a list's thousands of subscribers, each without notes),
    # and only those with some read theirs.
    def emit_batch(records, parent, path)
      return if records.empty?
      with_children = {}
      records.group_by(&:class).each do |model, group|
        plan(model)[:children].each do |assoc|
          keys = group.map { |record| record[assoc.active_record_primary_key] }.compact.uniq
          with_children[[ model, assoc.name ]] = keys.empty? ? Set.new : children_of(model, assoc, keys).distinct.pluck(assoc.foreign_key).to_set
        end
      end
      records.each do |record|
        here = [ record.class.name, record.id ]
        next if path.include?(here)
        write(record, parent)
        model = record.class
        plan(model)[:children].each do |assoc|
          key = record[assoc.active_record_primary_key]
          next unless with_children[[ model, assoc.name ]]&.include?(key)
          link = { 'model' => model.name, 'id' => record.id, 'association' => assoc.name.to_s }
          children_of(model, assoc, key).find_in_batches(batch_size: CHUNK_SIZE) { |children| emit_batch(children, link, path + [ here ]) } # the whole tree (the root was authorized)
        end
      end
    end

    # What an export does with a model's records, worked out once a model
    # (never for each record): the columns left out, its file columns and
    # binary ones, the associations its tree follows, its belongs_to
    def plan(model)
      @plans[model] ||= {
        skip: VueScaffold::Serialization.skip_columns(model),
        files: VueScaffold::Attachments.columns(model).keys,
        binary: model.columns.select { |column| column.type == :binary }.map(&:name).to_set,
        data: model.column_names.include?(VueScaffold::Auditable::COLUMN),
        children: VueScaffold::Serialization.child_associations(model).select { |assoc| child_model_allowed?(assoc.klass) },
        links: model.reflect_on_all_associations(:belongs_to)
      }
    end

    # a record's (or records') children through a has_many
    def children_of(model, assoc, keys)
      scope = assoc.klass.unscoped.where(assoc.foreign_key => keys)
      assoc.type ? scope.where(assoc.type => model.polymorphic_name) : scope
    end

    # a record into the file (its chunk written when full)
    def write(record, parent)
      entry = record_hash(record)
      entry['_model'] = record.class.name
      entry['_parent'] = parent if parent
      json = entry.to_json
      bytes = @chunk_bytes
      flush if @buffer.any? && @buffer_bytes + json.bytesize > bytes # (a big record: a chunk of its own)
      @buffer << json
      @buffer_labels << [ record.class, record.id ] # (its label: only if it's too big, label_of)
      @buffer_bytes += json.bytesize
      @records += 1
      flush if @buffer.size >= CHUNK_SIZE || @buffer_bytes >= bytes
    end

    # the models outside the permission framework (VueScaffold::
    # NON_PERMISSIBLES: users, groups, memberships, permissions, notes, ...)
    # are exported by site admins only, with a record too; every other model
    # (the gem's languages, translations and menus included) as the
    # "serialize" permission allows (given, or inherited from a parent with
    # descendants)
    def authorized(model, scope)
      return scope if VueScaffold::Serialization.admin?(@user)
      return scope.none if VueScaffold::NON_PERMISSIBLES.include?(model.name) || VueScaffold.unruled_model?(model)
      # rules of its own without a query: record by record
      return scope.to_a.select { |record| !record.respond_to?(:authorized_for?) || record.authorized_for?(@user, 'serialize') } unless model.respond_to?(:authorized_query)
      query = model.authorized_query(@user, 'serialize')
      VueScaffold.denied_query?(query) ? scope.none : scope.merge(query)
    end

    # Below an exported record its whole tree goes, without checking grants
    # on each child: notes, and models without rules of their own (:private:
    # the app's responsibility). The platform's records never go below an
    # app's (child_associations); below the platform's own (users, groups:
    # site admins' exports only), the platform's other records as well.
    def child_model_allowed?(model)
      return true if VueScaffold::Serialization.admin?(@user) || model.name == 'VueScaffold::Comment'
      !VueScaffold::NON_PERMISSIBLES.include?(model.name)
    end

    # a belongs_to value: the target's model, id and unique key (each target
    # read once, for the last 10,000 named: a project's tasks name it once)
    def reference(target_class, id)
      @references.clear if @references.size > 10_000
      @references[[ target_class.name, id ]] ||= begin
        columns = ([ target_class.primary_key ] + VueScaffold::Serialization.unique_indexes(target_class).flatten).uniq & target_class.column_names # (its key's columns alone: never its files)
        target = target_class.unscoped.select(columns).find_by(target_class.primary_key => id)
        { '_ref_' => target_class.name, 'id' => id, 'key' => VueScaffold::Serialization.unique_key(target) }.compact
      end
    end

    def record_hash(record)
      model = record.class
      plan = plan(model)
      skip = plan[:skip]
      binary = plan[:binary]
      hash = {}
      record.attributes.each do |column, value|
        next if skip.include?(column)
        hash[column] = if value.is_a?(Range) || (value.is_a?(String) && binary.include?(column)) then VueScaffold::Attachments.json_value(model, column, value) # (a range as text, bytes in base64)
                       elsif value.respond_to?(:iso8601) && !value.is_a?(Date) then value.iso8601(6) # (to the microsecond, as stored: JSON's default, milliseconds, would change every time restored)
                       else value
                       end
      end
      # its files' names, types and sizes (only those of __vs_data__)
      files = VueScaffold::Attachments.meta_of(record[VueScaffold::Auditable::COLUMN], plan[:files] & hash.keys) if plan[:data] && record.has_attribute?(VueScaffold::Auditable::COLUMN)
      hash[VueScaffold::Auditable::COLUMN] = { VueScaffold::Attachments::META => files } if files.present?
      plan[:links].each do |assoc|
        fk = assoc.foreign_key.to_s
        next if hash[fk].nil? || skip.include?(fk)
        target_class = assoc.polymorphic? ? record[assoc.foreign_type].to_s.safe_constantize : (assoc.klass rescue nil)
        next unless target_class
        hash[fk] = reference(target_class, hash[fk])
      end
      hash
    end
  end

  class Importer
    Result = Struct.new(:counts, :errors, keyword_init: true) do
      def ok? = errors.empty?
      def total = counts.values.sum { |c| c[:created] + c[:updated] }
    end

    # progress: called after each chunk with (fraction read 0..1, records so far)
    def initialize(user, overwrite: false, progress: nil)
      @user = user
      @overwrite = overwrite
      @progress = progress
    end

    # How the file's columns differ from this database's, before anything is
    # restored (it reads the file's header and schema only): [{ model:,
    # added:, removed:, required: }] per model of the file's tree (empty:
    # they match). added: columns made since the export (existing rows keep
    # their value, new ones get the default); removed: columns (and
    # associations) in the file this database no longer has (their values
    # are dropped); required: added ones that are NOT NULL without a default
    # (a recreated record fails). source: the file's path, an IO, or its text.
    def schema_changes(model, source)
      reader(source) do
        header(model)
        schema = next_chunk(HEAD_LIMIT)&.dig('schema')
        raise Error, I18n.t('serialization.json_invalid') unless schema.is_a?(Hash)
        schema.filter_map do |name, info|
          klass = name.safe_constantize
          next { model: name, added: [], removed: [ I18n.t('serialization.association') ], required: [] } unless klass.is_a?(Class) && klass < ActiveRecord::Base
          columns = Array(info['columns'])
          added = VueScaffold::Serialization.exported_columns(klass) - columns
          removed = columns - klass.column_names
          removed += Array(info['associations']).reject { |a| klass.reflect_on_association(a.to_sym) }.map { |a| "#{a} (#{I18n.t('serialization.association')})" }
          next if added.empty? && removed.empty?
          required = added.select do |column_name|
            column = klass.columns_hash[column_name]
            !column.null && column.default.nil? && column.default_function.nil? && column_name != klass.primary_key
          end
          { model: klass, added: added, removed: removed, required: required }
        end
      end
    end

    # Restores the records of a file into `model` (under `parent`, through its
    # has_many `association`, when given). All or nothing. source: the
    # file's path, an IO, or its text.
    def import(model, source, parent: nil, association: nil)
      @model = model
      @counts = Hash.new { |h, k| h[k] = { created: 0, updated: 0, skipped: 0 } }
      @errors = []
      @remapped = {}  # [model name, id in the file] => id here, when they differ
      @parents = {}   # [model name, id here, column] => a parent's key column (associations on another primary key)
      @found = {}     # [model name, id] => a reference's target is here (resolve)
      @present = {}   # model name => ids of the chunk's records already here (prefetch_existing)
      @loaded = {}    # [model name, id] => the chunk's records already here, read whole (overwriting)
      @link = {}
      if parent && association
        @link[association.foreign_key.to_s] = parent[association.active_record_primary_key]
        @link[association.type.to_s] = parent.class.polymorphic_name if association.type
      end
      begin
        reader(source) do
          header(model)
          next_chunk(HEAD_LIMIT) # (the schema: compared before, schema_changes)
          # a savepoint when called inside a transaction: only the restore is undone
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.no_touching do
              VueScaffold::Audit.set(message: 'import') if defined?(VueScaffold::Audit) && VueScaffold::Audit.respond_to?(:set)
              # the file's records with the import permission (WriteGuard); the
              # trees below them as exported (import_entry)
              VueScaffold::WriteGuard.with_action_permission(nil, 'deserialize') do
                importing = Thread.current[:vs_importing]
                Thread.current[:vs_importing] = true
                restore
              ensure
                Thread.current[:vs_importing] = importing
              end
            end
          end
        end
        reset_sequences
      rescue Abort
        @counts = {} # rolled back: nothing was imported
      end
      Result.new(counts: @counts, errors: @errors)
    rescue Error => e
      Result.new(counts: {}, errors: [ e.message ])
    end

    private

    # The file, read a line at a time, each line no longer than its limit
    # (read_line): a crafted file can't make it hold more. source: the
    # file's path (a Pathname: only then is anything opened), an IO, or its
    # text (a String is always content).
    def reader(source)
      @io = case source
            when Pathname then File.open(source, 'rb')
            when String then StringIO.new(source.b)
            else source
            end
      @size = (@io.respond_to?(:size) && @io.size) || 0
      @index = 0
      yield
    rescue Errno::ENOENT
      raise Error, I18n.t('serialization.json_invalid')
    ensure
      @io.close if source.is_a?(Pathname) && @io.respond_to?(:close) rescue nil
    end

    # the next line, without its newline (nil at the end); one that doesn't
    # end within `limit` bytes isn't an export's (never read any further)
    def read_line(limit)
      line = @io.gets("\n", limit + 1)
      return nil if line.nil?
      raise Error, I18n.t('serialization.json_invalid') if line.bytesize > limit && !line.end_with?("\n")
      line.chomp
    end

    def header(model)
      line = read_line(HEAD_LIMIT)
      document = (JSON.parse(line.to_s) rescue nil)
      raise Error, I18n.t('serialization.json_invalid') unless document.is_a?(Hash) && document['format'] == FORMAT
      raise Error, I18n.t('serialization.version_mismatch', version: document['version']) unless document['version'] == VERSION
      raise Error, I18n.t('serialization.model_mismatch', model: model.model_name.human) unless document['model'] == model.name
      # an export has its file id, salt and key check (one written by hand:
      # not an export)
      raise Error, I18n.t('serialization.json_invalid') unless document['file'].to_s.match?(/\A\h{32}\z/) && document['check'].present? && document['salt'].present?
      @file_id = document['file']
      @key = VueScaffold::Serialization.chunk_key(document['salt'])
      # another key (or a header changed): before any chunk is opened
      raise Error, I18n.t('serialization.encryption_mismatch') unless ActiveSupport::SecurityUtils.secure_compare(document['check'].to_s, VueScaffold::Serialization.key_check(@key, @file_id))
    end

    # the next chunk, opened (nil at the end of the file)
    # A chunk that fails to open, whichever it is: the key is right (the
    # header's check), so the file was changed or damaged since it was
    # exported.
    def next_chunk(limit = VueScaffold::Serialization.chunk_limit)
      line = read_line(limit)
      return nil if line.nil?
      payload = begin
        VueScaffold::Serialization.open_chunk(@key, @file_id, @index, line)
      rescue Error
        raise Error, I18n.t('serialization.tampered', part: @index + 1)
      end
      @index += 1
      payload
    end

    def restore
      records = 0
      loop do
        payload = next_chunk
        raise Error, I18n.t('serialization.truncated') unless payload.is_a?(Hash) # no end: cut short
        if payload.key?('end')
          ending = payload['end']
          raise Error, I18n.t('serialization.tampered', part: @index) unless ending.is_a?(Hash) && ending['records'] == records && ending['chunks'] == @index - 2
          raise Error, I18n.t('serialization.tampered', part: @index + 1) unless read_line(VueScaffold::Serialization.chunk_limit).nil? # (nothing after the end)
          break
        end
        entries = Array(payload['records'])
        prefetch_existing(entries)
        entries.each { |entry| import_entry(entry); records += 1 }
        @progress&.call(@size.to_i > 0 && @io.respond_to?(:pos) ? [ @io.pos.to_f / @size, 1.0 ].min : 0.0, records)
      end
    end

    # Which of a chunk's records are here already, by id: one query a model
    # for the chunk (existing: never one a record)
    # (overwriting: read whole, for the chunk at once)
    def prefetch_existing(entries)
      @present = {}
      @loaded = {}
      entries.group_by { |entry| entry.is_a?(Hash) ? entry['_model'].to_s : nil }.each do |name, group|
        model = name.to_s.safe_constantize
        next unless model.is_a?(Class) && model < ActiveRecord::Base
        ids = group.filter_map { |entry| entry[model.primary_key] }.reject { |id| id.is_a?(Hash) || id.is_a?(Array) }.uniq
        next @present[model.name] = Set.new if ids.empty?
        if @overwrite
          found = model.unscoped.where(model.primary_key => ids).to_a
          found.each { |record| @loaded[[ model.name, record.id.to_s ]] = record }
          @present[model.name] = found.to_set { |record| record.id.to_s }
        else
          @present[model.name] = model.unscoped.where(model.primary_key => ids).pluck(model.primary_key).to_set { |id| id.to_s }
        end
      end
    end

    # A record of the file: a root (no _parent: its grants are checked) or a
    # child, landing under the record it is nested in.
    def import_entry(entry)
      raise Error, I18n.t('serialization.json_invalid') unless entry.is_a?(Hash)
      parent = entry['_parent']
      if parent
        parent_model = parent['model'].to_s.safe_constantize
        assoc = parent_model.respond_to?(:reflect_on_association) && parent_model.reflect_on_association(parent['association'].to_s.to_sym)
        error(parent_model || @model, entry, I18n.t('serialization.unknown_association', name: parent['association'])) unless assoc
        # only what an export takes along (never the platform's records below
        # an app's, nor audits, sessions or a record's grants), whatever the file
        error(assoc.klass, entry, I18n.t('serialization.association_refused', name: parent['association'])) unless VueScaffold::Serialization.child_associations(parent_model).any? { |a| a.name == assoc.name }
        model = entry_model(entry, assoc.klass)
        link = { assoc.foreign_key.to_s => parent_key(parent_model, parent['id'], assoc.active_record_primary_key) }
        link[assoc.type.to_s] = parent_model.polymorphic_name if assoc.type
        import_record(model, entry, link)
      else
        import_record(entry_model(entry, @model), entry, @link, root: true)
      end
    end

    # the entry's model: the expected one, or one of its subclasses (STI)
    def entry_model(entry, expected)
      model = entry['_model'].to_s.safe_constantize
      return model if model.is_a?(Class) && model <= expected
      error(expected, entry, I18n.t('serialization.unknown_association', name: entry['_model']))
    end

    # the value a child's foreign key takes: the parent's id here (or the
    # column the association uses)
    def parent_key(parent_model, file_id, column)
      id = @remapped[[ parent_model.name, file_id.to_s ]] || file_id
      return id if column.to_s == parent_model.primary_key
      @parents.clear if @parents.size > 10_000
      @parents[[ parent_model.name, id, column ]] ||= parent_model.unscoped.where(parent_model.primary_key => id).pick(column)
    end

    # root: a record of the file (its grants are checked); below it, its tree
    # as exported: the encrypted file guarantees it, and each child lands
    # under the record it is nested in, whatever its file says.
    def import_record(model, entry, link, root: false)
      attributes = VueScaffold::Attachments.restore_attributes(model, entry.except(*ENTRY_KEYS))
      file_id = attributes[model.primary_key]
      record = existing(model, attributes, whole: @overwrite || root)
      # authorization first, whatever happens next (skipped, updated or
      # created): a root that exists must be one the user may deserialize,
      # since its tree lands under it either way
      return error(model, attributes, I18n.t('serialization.unauthorized')) if root && record && !allowed?(record)
      if record && !@overwrite
        @counts[model.name][:skipped] += 1
      else
        new_record = record.nil?
        record ||= model.new
        attributes.each do |column, value|
          next unless model.columns_hash.key?(column)
          next if column == model.primary_key && !new_record
          next if column == VueScaffold::Auditable::COLUMN # only its files' entries, below (created_by/updated_by: this import's)
          record[column] = value.is_a?(Hash) && value.key?('_ref_') && (assoc = reference_association(model, column)) ? resolve(model, column, value, assoc) : value # (a JSON value shaped like one: a value)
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
      @remapped[[ model.name, file_id.to_s ]] = record.id if file_id && record.id.to_s != file_id.to_s
      (@present[model.name] ||= Set.new) << record.id.to_s # (here now: the same id later in the chunk finds it)
    end

    Present = Struct.new(:id) # a record here, by its id (skipped: nothing of it read)

    # The record this one is in the database already: same id, else same
    # unique columns. By id: known from the chunk's lookup (prefetch_existing),
    # read only when it's needed whole (overwritten, or a root's grants
    # checked), else just its id.
    def existing(model, attributes, whole: true)
      id = attributes[model.primary_key]
      if id && (present = @present[model.name])
        return whole ? (@loaded.delete([ model.name, id.to_s ]) || model.unscoped.find_by(model.primary_key => id)) : Present.new(id) if present.include?(id.to_s)
      elsif id
        found = model.unscoped.find_by(model.primary_key => id)
        return found if found
      end
      VueScaffold::Serialization.unique_indexes(model).each do |columns|
        next if columns.any? { |c| !attributes.key?(c) || attributes[c].nil? || attributes[c].is_a?(Hash) }
        found = model.unscoped.find_by(columns.to_h { |c| [ c, attributes[c] ] })
        return found if found
      end
      nil
    end

    # The belongs_to whose foreign key the column is, or nil: only those
    # hold references (an export writes them for foreign keys only)
    def reference_association(model, column)
      (@reference_associations ||= {})[model.name] ||= model.reflect_on_all_associations(:belongs_to).to_h { |assoc| [ assoc.foreign_key.to_s, assoc ] }
      @reference_associations[model.name][column.to_s]
    end

    # The id here of the record a reference names: a record of the
    # association's model (a polymorphic one: of a model), found by its id,
    # or by a unique key of its own (as an export writes it), nothing else.
    def resolve(model, column, reference, assoc)
      target = reference['_ref_'].to_s.safe_constantize
      target = nil unless target.is_a?(Class) && target < ActiveRecord::Base && (assoc.polymorphic? || target <= assoc.klass || assoc.klass <= target)
      id = reference['id']
      if target
        mapped = @remapped[[ target.name, id.to_s ]]
        return mapped if mapped
        @found.clear if @found.size > 10_000
        return id if @found[[ target.name, id.to_s ]] ||= target.unscoped.exists?(target.primary_key => id) # (each target asked once: a list's subscribers name it once)
        key = reference['key']
        if key.is_a?(Hash) && key.any? && VueScaffold::Serialization.unique_indexes(target).any? { |columns| columns.sort == key.keys.map(&:to_s).sort }
          found = target.unscoped.find_by(key)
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
      label = attributes['name'] || attributes['login'] || attributes['title'] || attributes[model.primary_key] if attributes.is_a?(Hash)
      @errors << "#{model.model_name.human} #{label}: #{message}".squeeze(' ')
      raise Abort
    end

    def reset_sequences
      @counts.each_key do |name|
        model = name.safe_constantize
        model.connection.reset_pk_sequence!(model.table_name) if model && model.columns_hash[model.primary_key]&.type == :integer
      end
    end
  end

  # Exports made in the background (VueScaffold::ExportJob): the file is
  # written here, then downloaded by whoever asked for it (a user, or a
  # visitor's session), as long as it's kept (READY_TTL); in the gem's file
  # cache directory (share it between the app's servers and its job
  # workers), else the app's tmp/. Its progress and result: Pending's
  # statuses (kind export), sent to the owner's browsers.
  module Exports
    QUEUED_TTL = 86_400 # a job not done within a day: gone
    READY_TTL = 3600 # a finished export: downloaded within an hour
    TOKEN = /\A\h{32}\z/ # (as Pending::TOKEN)

    module_function

    def dir
      base = VueScaffold::Attachments.cache_dir || Rails.root.join('tmp', 'cache')
      base.join('exports').tap { |path| FileUtils.mkdir_p(path) }
    end

    def path(token) = dir.join("#{token}.vsdump")
    def part_path(token) = dir.join("#{token}.vsdump.part")
    def meta(token) = (JSON.parse(File.read(dir.join("#{token}.meta"))) rescue nil)
    def write_meta(token, values) = File.write(dir.join("#{token}.meta"), meta(token).to_h.merge(values).to_json)

    # a new export, for its owner and model: its token
    def create(owner:, model:, filename:)
      key = Pending.owner_key(owner) or raise ArgumentError, 'an export needs an owner (a user, or a visitor session)'
      sweep
      token = SecureRandom.hex(16)
      File.write(dir.join("#{token}.meta"), { 'user' => key, 'model' => model.name, 'filename' => filename, 'queued_at' => Time.now.to_i }.to_json)
      token
    end

    # written whole: ready to download
    def ready!(token)
      File.rename(part_path(token), path(token))
      write_meta(token, 'ready_at' => Time.now.to_i)
    end

    # the finished file, for its owner and model only (nil: someone else's,
    # not ready, gone or expired)
    def find(token, owner:, model:)
      return nil unless token.to_s.match?(TOKEN)
      meta = meta(token)
      return nil unless Pending.owned?(meta, owner) && meta['model'] == model.name && meta['ready_at']
      return nil unless File.exist?(path(token)) && meta['ready_at'].to_i >= Time.now.to_i - READY_TTL
      path(token)
    end

    def delete(token)
      return unless token.to_s.match?(TOKEN)
      [ "#{token}.vsdump", "#{token}.vsdump.part", "#{token}.meta" ].each { |name| File.delete(dir.join(name)) rescue nil }
    end

    # (finished ones past READY_TTL, unfinished ones past QUEUED_TTL)
    def sweep
      Dir.glob(dir.join('*.meta')).each do |file|
        token = File.basename(file, '.meta')
        meta = meta(token).to_h
        expired = meta['ready_at'] ? meta['ready_at'].to_i < Time.now.to_i - READY_TTL : File.mtime(file) < Time.now - QUEUED_TTL
        delete(token) if expired
      rescue SystemCallError
        nil
      end
    end
  end

  # Uploaded files waiting to be imported (for the schema question, then the
  # background job): in the gem's file cache directory
  # (config.attachment_cache_path; share it between the app's servers and
  # its job workers), else the app's tmp/. Each belongs to the user and
  # model it was uploaded for; it stays encrypted, as uploaded, and goes
  # after the import, on cancel, or after TTL unanswered.
  module Pending
    TTL = 3600 # seconds an upload waits for its confirmation
    QUEUED_TTL = 7 * 86_400 # once queued: until its job is done (a long queue, reruns), at most a week
    STATUS_TTL = 86_400 # an import's last state (its result, until seen) after its last change
    TOKEN = /\A\h{32}\z/

    module_function

    def dir
      base = VueScaffold::Attachments.cache_dir || Rails.root.join('tmp', 'cache')
      base.join('imports').tap { |path| FileUtils.mkdir_p(path) }
    end

    def path(token) = dir.join("#{token}.dump")

    # Who an upload, its import and its status belong to: a user, or a
    # visitor's session (its key, VueScaffold::Live.visitor_key: an import
    # the Anonymous group may make). Never blank: a blank owner matches nothing.
    def owner_key(owner)
      case owner
      when String then owner.present? ? "visitor:#{owner}" : nil
      when nil then nil
      else owner.id.present? ? owner.id.to_s : nil
      end
    end

    def owned?(record, owner) = record.is_a?(Hash) && (key = owner_key(owner)).present? && record['user'] == key

    # keeps an upload (copied from its temporary file: never read whole);
    # returns its token
    def keep(file, user:, model:)
      raise ArgumentError, 'an upload needs an owner (a user, or a visitor session)' unless owner_key(user)
      sweep
      token = SecureRandom.hex(16)
      source = file.respond_to?(:path) && file.path
      source ? FileUtils.cp(source, path(token)) : File.binwrite(path(token), file.read)
      File.write(dir.join("#{token}.meta"), { 'user' => owner_key(user), 'model' => model.name }.to_json)
      token
    end

    # its path, for that owner and model only (nil: someone else's, gone or expired)
    def find(token, user:, model:)
      return nil unless token.to_s.match?(TOKEN)
      meta = meta(token)
      return nil unless owned?(meta, user) && meta['model'] == model.name
      return nil unless File.exist?(path(token)) && File.mtime(path(token)) >= Time.now - (meta['queued_at'] ? QUEUED_TTL : TTL)
      path(token)
    end

    def meta(token) = (JSON.parse(File.read(dir.join("#{token}.meta"))) rescue nil)

    def write_meta(token, values) = File.write(dir.join("#{token}.meta"), meta(token).to_h.merge(values).to_json)

    # handed to its job: kept until the job is done (QUEUED_TTL), not TTL
    def queued!(token) = write_meta(token, 'queued_at' => Time.now.to_i)



    # the owner's answer "don't import it": theirs only (no owner: nothing)
    def cancel(token, user)
      return unless token.to_s.match?(TOKEN) && owned?(meta(token), user)
      delete(token)
    end

    # the file gone (its job is done)
    def delete(token)
      return unless token.to_s.match?(TOKEN)
      [ "#{token}.dump", "#{token}.meta" ].each { |name| File.delete(dir.join(name)) rescue nil }
    end

    # An import's last state, for its owner's browsers (the person signed in:
    # they get it again when they connect, until they've seen its result):
    # { 'id', 'user', 'state' => queued | running | done, 'percent', 'records',
    #   'ok', 'model', 'message' }. A small file next to the upload, in the
    # directory the app's servers and job workers already share: no shared
    # cache needed.
    def status_path(token) = dir.join("#{token}.status")

    def write_status(token, user, values)
      return unless token.to_s.match?(TOKEN) && owner_key(user)
      file = status_path(token)
      File.write("#{file}.tmp", values.stringify_keys.merge('id' => token, 'user' => owner_key(user)).to_json)
      File.rename("#{file}.tmp", file) # (whole: a browser connecting meanwhile never reads half of it)
    rescue SystemCallError
      nil
    end

    def statuses(user)
      return [] unless owner_key(user)
      Dir.glob(dir.join('*.status')).sort.filter_map do |file|
        next if File.mtime(file) < Time.now - STATUS_TTL
        status = JSON.parse(File.read(file)) rescue nil
        status if owned?(status, user)
      end
    end

    # its result seen (in one of the owner's browsers): gone
    # (the status it was: its kind, import or export)
    def seen!(token, user)
      return false unless token.to_s.match?(TOKEN)
      status = JSON.parse(File.read(status_path(token))) rescue nil
      return false unless owned?(status, user)
      File.delete(status_path(token))
      status
    rescue SystemCallError
      false
    end

    # (unanswered ones, and queued ones a job never finished)
    def sweep
      Dir.glob(dir.join('*.dump')).each do |file|
        token = File.basename(file, '.dump')
        ttl = meta(token)&.key?('queued_at') ? QUEUED_TTL : TTL
        delete(token) if File.mtime(file) < Time.now - ttl
      rescue SystemCallError
        nil
      end
      Dir.glob(dir.join('*.status')).each { |file| File.delete(file) if File.mtime(file) < Time.now - STATUS_TTL rescue nil } # (results never seen)
    end
  end
end
