# Files kept in a column of the record itself: a bytea column (the bytes),
# or a text column declared `form_ui: :file` (the bytes in base64). No
# storage service, no separate table: the file goes and comes with its row.
#
#   columns: {
#     contract: { options: { accept: '.pdf,image/*', max_size: 5.megabytes } },  # a bytea column
#     photo: { form_ui: :file }                                                  # a text column, base64
#   }
#
# A column named <column>_filename, and one named <column>_content_type,
# when the table has them, keep the file's name and type (options
# filename_column: and content_type_column: name others). Without them the
# name is made from the record's label and the type found from the bytes.
#
# Forms send a new file over the socket as { filename, content_type, data }
# (data in base64), null to remove it; the value the form was given back
# (no data) leaves it as it is. Files are downloaded over HTTP:
# GET <record's path>/attachment?column=<column> (the record's read
# permission and the column's).
#
# Lists never load the files: their sizes come from the database.
module VueScaffold::Attachments
  # images a browser may show in the page (inline); anything else is a download
  INLINE_TYPES = %w[image/png image/jpeg image/gif image/webp image/avif].freeze

  module_function

  # column => its settings, for the model's file columns
  def columns(model)
    return {} unless model.respond_to?(:vs_normalized_config)
    (model.vs_normalized_config['columns'] || {}).each_with_object({}) do |(col, data), map|
      next unless data['form_ui'].to_s == 'file' && model.columns_hash.key?(col)
      options = data['options'] || {}
      map[col] = {
        'storage' => options['storage'],
        'filename_column' => options['filename_column'],
        'content_type_column' => options['content_type_column'],
        'max_size' => options['max_size'],
        'accept' => options['accept']
      }
    end
  end

  def column?(model, col) = columns(model).key?(col.to_s)

  # Whether the model may have file columns, from its schema and vs_config
  # alone (asked while its config is being built: never from that config).
  def any?(model)
    return true if model.columns_hash.values.any? { |c| c.type == :binary && !c.array }
    declared = ((model.vs_config rescue nil) || {}).deep_stringify_keys['columns'] || {}
    declared.values.any? { |c| c.is_a?(Hash) && c['form_ui'].to_s == 'file' }
  rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
    false
  end

  # The settings a file column gets in the model's config (model.rb), its
  # companion columns found by name.
  def configure(model, col, sql_column, config)
    options = (config['options'] ||= {})
    options['storage'] = sql_column.type == :binary ? 'binary' : 'base64'
    %w[filename content_type].each do |part|
      key = "#{part}_column"
      options[key] = options[key].to_s if options[key]
      options[key] ||= "#{col}_#{part}" if model.columns_hash.key?("#{col}_#{part}")
      options.delete(key) unless options[key] && model.columns_hash.key?(options[key])
    end
    options['max_size'] = (options['max_size'] || VueScaffold.config.attachment_max_size).to_i
    config['ui'] ||= :file
    config.delete('search_sql') # not searched (nor in the text search)
    config['sortable'] = false
  end

  # The companion columns (kept by uploads, not typed in a form).
  def companion_columns(model) = columns(model).values.flat_map { |c| c.values_at('filename_column', 'content_type_column') }.compact

  # SQL for the file's size in bytes (base64: from its length, no decoding)
  def size_sql(model, col)
    column = "#{model.quoted_table_name}.#{model.connection.quote_column_name(col)}"
    if columns(model).dig(col, 'storage') == 'binary'
      "octet_length(#{column})"
    else
      "(length(#{column}) * 3 / 4 - (CASE WHEN right(#{column}, 2) = '==' THEN 2 WHEN right(#{column}, 1) = '=' THEN 1 ELSE 0 END))"
    end
  end

  def size_alias(col) = "#{col}__vs_size"

  # A list query that leaves the files out (their sizes in their place),
  # unless it chooses its own columns.
  def list_select(query, model, cols)
    return query if cols.empty? || query.select_values.any?
    conn = model.connection
    keep = (model.column_names - cols).map { |c| "#{model.quoted_table_name}.#{conn.quote_column_name(c)}" }
    sizes = cols.map { |c| "#{size_sql(model, c)} AS #{conn.quote_column_name(size_alias(c))}" }
    query.select(Arel.sql((keep + sizes).join(', ')))
  end

  # The file's bytes, or nil
  def bytes(record, col)
    return nil unless record.has_attribute?(col)
    value = record[col]
    return nil if value.nil? || value == ''
    columns(record.class).dig(col, 'storage') == 'binary' ? value.to_s.b : (Base64.decode64(value.to_s) rescue nil)
  end

  def size(record, col)
    if record.has_attribute?(size_alias(col))
      record[size_alias(col)]&.to_i
    elsif record.has_attribute?(col)
      bytes(record, col)&.bytesize
    end
  end

  # What a list, a form and the Properties view get for the file: its name,
  # type, size and download URL; nil when there is none.
  def info(record, col)
    size = size(record, col)
    return nil if size.nil?
    settings = columns(record.class)[col] || {}
    content_type = (record[settings['content_type_column']] if settings['content_type_column']).presence
    content_type ||= (detect(bytes(record, col), nil) if record.has_attribute?(col))
    {
      'filename' => filename(record, col, content_type),
      'content_type' => content_type,
      'size' => size,
      'url' => (url(record, col) if record.persisted?)
    }.compact
  end

  def url(record, col) = "#{record.class.vs_member_path('attachment', id: record.id)}?column=#{CGI.escape(col)}"

  def filename(record, col, content_type = nil)
    settings = columns(record.class)[col] || {}
    name = (record[settings['filename_column']] if settings['filename_column']).to_s.presence
    return name if name
    base = [ record.try(:to_label).to_s.parameterize.presence, col ].compact.join('-')
    extension = Marcel::Magic.new(content_type.to_s).extensions.first if content_type.present?
    extension ? "#{base}.#{extension}" : base
  end

  def detect(data, name) = data ? Marcel::MimeType.for(StringIO.new(data), name: name) : nil

  # An upload from a form's parameters: { 'filename', 'content_type', 'data' }
  # (base64). :keep for the value the form was given (no data), :remove for
  # null or ''.
  def upload(value)
    value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
    return :remove if value.nil? || value == ''
    return :keep unless value.is_a?(Hash) && value.key?('data')
    data = value['data'].to_s.sub(/\Adata:[^,]*,/, '') # a data URL's header, if sent
    bytes = Base64.strict_decode64(data) rescue nil
    return :invalid unless bytes
    { 'filename' => File.basename(value['filename'].to_s.tr('\\', '/')).first(255).presence, 'bytes' => bytes }
  end

  # The message for an upload that may not go in, or nil.
  def refusal(model, col, upload)
    return I18n.t('scaffold.errors.files.invalid') if upload == :invalid
    return nil unless upload.is_a?(Hash)
    settings = columns(model)[col]
    max = settings['max_size'].to_i
    return I18n.t('scaffold.errors.files.too_large', size: ActiveSupport::NumberHelper.number_to_human_size(max)) if max.positive? && upload['bytes'].bytesize > max
    accept = settings['accept'].to_s.split(',').map(&:strip).reject(&:empty?)
    if accept.any? && !accepted?(accept, upload['filename'], detect(upload['bytes'], upload['filename']))
      return I18n.t('scaffold.errors.files.not_accepted', accept: accept.join(', '))
    end
    nil
  end

  # accept as the file input has it: extensions (.pdf), types (image/png) or
  # families (image/*)
  def accepted?(accept, filename, content_type)
    extension = File.extname(filename.to_s).downcase
    accept.any? do |item|
      item = item.downcase
      if item.start_with?('.') then extension == item
      elsif item.end_with?('/*') then content_type.to_s.start_with?(item.delete_suffix('*'))
      else content_type.to_s == item
      end
    end
  end

  # Puts an upload (or its removal) in the record and its companion columns.
  def assign(record, col, upload)
    settings = columns(record.class)[col]
    return if upload == :keep || settings.nil?
    if upload == :remove
      record[col] = nil
      record[settings['filename_column']] = nil if settings['filename_column']
      record[settings['content_type_column']] = nil if settings['content_type_column']
      return
    end
    record[col] = settings['storage'] == 'binary' ? upload['bytes'] : Base64.strict_encode64(upload['bytes'])
    record[settings['filename_column']] = upload['filename'] if settings['filename_column']
    record[settings['content_type_column']] = detect(upload['bytes'], upload['filename']) if settings['content_type_column']
  end

  # In the audit trail a file is described (name, size, digest), not kept:
  # a change to another column would copy it again each time. A deleted
  # record keeps it (full: true), so the recycle bin can bring it back.
  def audit_value(model, col, value, full: false)
    binary = binary?(model, col)
    return value if value.nil? || !(binary || column?(model, col))
    data = binary ? value.to_s.b : (Base64.decode64(value.to_s) rescue '')
    described = { 'file' => true, 'size' => data.bytesize, 'sha256' => Digest::SHA256.hexdigest(data) }
    full ? described.merge('base64' => Base64.strict_encode64(data)) : described
  end

  # Attributes from the trail (or an export) back as the columns take them:
  # a kept file decoded; a described one (no content) left out.
  def restore_attributes(model, attributes)
    return attributes unless attributes.is_a?(Hash)
    cols = columns(model)
    attributes.each_with_object({}) do |(col, value), result|
      if (cols.key?(col) || binary?(model, col)) && value.is_a?(Hash) && value['file']
        next unless value.key?('base64')
        result[col] = binary?(model, col) ? Base64.strict_decode64(value['base64'].to_s) : value['base64']
      else
        result[col] = value
      end
    end
  end

  # bytea values in JSON (an export): base64, as the trail keeps them
  def export_value(model, col, value)
    return value unless value.is_a?(String) && binary?(model, col)
    { 'file' => true, 'base64' => Base64.strict_encode64(value.b) }
  end

  def binary?(model, col) = model.columns_hash[col.to_s]&.type == :binary
end
