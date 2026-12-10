# Files kept in a column of the record itself: a bytea column (the bytes),
# or a text column declared `form_ui: :file` (the bytes in base64). No
# storage service, no separate table: the file goes and comes with its row.
#
#   columns: {
#     contract: { options: { accept: '.pdf,image/*', max_size: 5.megabytes } },  # a bytea column
#     photo: { form_ui: :file }                                                  # a text column, base64
#   }
#
# The file's name, type and size are kept in the record's __vs_data__
# column (the gem's jsonb, added to the table of every model with a file
# column): { "files": { "<column>": { "filename", "content_type", "size" } } }.
# Lists read them from there, never the file. The gem writes them with each
# upload; code of the app's own that writes a file column must keep them in
# step (VueScaffold::Attachments.assign does both). A file without them
# (written elsewhere) gets a name from the record's label, its type found
# from its bytes, its size from the database.
#
# Forms send a new file over the socket as { filename, content_type, data }
# (data in base64), null to remove it; the value the form was given back
# (no data) leaves it as it is.
#
# Over HTTP, at the record's path (VueScaffold::AttachmentsController), for
# the gem's screens and the app's own pages and programs alike:
#   GET        <record path>/attachment?column=photo      the file (&inline=1: an image, in the page)
#   POST|PUT   <record path>/attachment?column=photo      a new file (multipart "file")
#   DELETE     <record path>/attachment?column=photo      no file
# Signed in by the session, or an API token (Token-Login, Token-Key).
#
# Lists never load the files: their sizes come from the database. The audit
# trail and exports keep bytea values in base64 (JSON has no bytes).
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
      map[col] = { 'storage' => options['storage'], 'max_size' => options['max_size'], 'accept' => options['accept'] }
    end
  end

  META = 'files' # the key in __vs_data__

  # The file's name, type and size as the gem kept them, or nil
  def meta(record, col)
    return nil unless record.has_attribute?(VueScaffold::Auditable::COLUMN)
    data = record[VueScaffold::Auditable::COLUMN]
    entry = data.dig(META, col.to_s) if data.is_a?(Hash) && data[META].is_a?(Hash)
    entry.is_a?(Hash) ? entry : nil
  end

  # Keeps (or, with nil, drops) a file's entry in the record's __vs_data__
  def write_meta(record, col, entry)
    column = VueScaffold::Auditable::COLUMN
    return unless record.has_attribute?(column)
    data = (record[column].is_a?(Hash) ? record[column] : {}).deep_dup
    files = data[META].is_a?(Hash) ? data[META] : {}
    entry ? files[col.to_s] = entry : files.delete(col.to_s)
    files.empty? ? data.delete(META) : data[META] = files
    record[column] = data
  end

  # The files entries of a __vs_data__ value (a snapshot, an export), for
  # these columns; without their link secrets unless secrets: true (a copy
  # of an entry never brings back public links that were reset)
  def meta_of(data, cols = nil, secrets: false)
    files = data.is_a?(Hash) && data[META].is_a?(Hash) ? data[META] : {}
    files = files.slice(*cols.map(&:to_s)) if cols
    secrets ? files : files.transform_values { |entry| entry.is_a?(Hash) ? entry.except(LINK_SECRET) : entry }
  end

  # A file's entry as it comes back (a restore, an import): the record's own
  # link secret kept, if it has one, never the copy's
  # Its digest and size are taken from the file itself, never the copy: an
  # entry naming another file's digest would serve that file from the
  # cache.
  def write_copied_meta(record, col, entry)
    current = meta(record, col)&.dig(LINK_SECRET).presence
    data = bytes(record, col.to_s)
    entry = nil if data.nil?
    if entry.is_a?(Hash)
      entry = entry.except(LINK_SECRET, DIGEST, 'size').merge(LINK_SECRET => current, DIGEST => Digest::SHA256.hexdigest(data), 'size' => data.bytesize).compact
    end
    write_meta(record, col, entry)
  end

  # Public links (url(public: true)) carry the file's link secret, kept in
  # its entry and made the first time a public link is asked for (uploads,
  # restores and imports never make one): a new secret ends every link
  # given out before.
  LINK_SECRET = 'link_secret'

  # The file's SHA-256 (hex), written with it: its name in the disk cache
  DIGEST = 'sha256'

  def new_link_secret = SecureRandom.urlsafe_base64(16)

  # The file's link secret: the one it has, else a new one, saved alone (no
  # other change, no callbacks)
  def link_secret(record, col)
    meta(record, col)&.dig(LINK_SECRET).presence || set_link_secret(record, col, only_if_missing: true)
  end

  # Ends every public link given out for the file: a new link secret, saved
  # at once (links made from now on work). Returns it, or nil (no file).
  #   VueScaffold::Attachments.reset_public_links(project, :contract)
  def reset_public_links(record, col) = set_link_secret(record, col.to_s, only_if_missing: false)

  # Writes the secret into the row's __vs_data__ in one statement, touching
  # nothing else in it (an edit saving at the same time loses nothing), and
  # into the record in memory, unchanged otherwise.
  def set_link_secret(record, col, only_if_missing:)
    column = VueScaffold::Auditable::COLUMN
    return nil unless record.persisted? && record.has_attribute?(column) && column?(record.class, col)
    model = record.class
    conn = model.connection
    data = conn.quote_column_name(column)
    path = ->(*keys) { conn.quote("{#{keys.join(',')}}") }
    sql = <<~SQL
      UPDATE #{model.quoted_table_name}
         SET #{data} = jsonb_set(jsonb_set(jsonb_set(COALESCE(#{data}, '{}'::jsonb),
                         #{path.(META)}, COALESCE(#{data} -> #{conn.quote(META)}, '{}'::jsonb)),
                         #{path.(META, col)}, COALESCE(#{data} -> #{conn.quote(META)} -> #{conn.quote(col)}, '{}'::jsonb)),
                         #{path.(META, col, LINK_SECRET)}, to_jsonb(#{conn.quote(new_link_secret)}::text))
       WHERE #{conn.quote_column_name(model.primary_key)} = #{conn.quote(record.id)}
         #{"AND COALESCE(#{data} -> #{conn.quote(META)} -> #{conn.quote(col)} ->> #{conn.quote(LINK_SECRET)}, '') = ''" if only_if_missing}
    SQL
    conn.update(sql, 'VueScaffold link secret') # (update, not exec_update: it clears the query cache)
    stored = model.unscoped.where(model.primary_key => record.id).pick(column) # (another request may have made it first)
    secret = meta_of(stored, [ col ], secrets: true).dig(col, LINK_SECRET)
    entry = (meta(record, col) || {}).merge(LINK_SECRET => secret)
    write_meta(record, col, entry)
    record.clear_attribute_changes([ column ])
    secret
  end

  def column?(model, col) = columns(model).key?(col.to_s)

  def max_size(model, col) = columns(model).dig(col.to_s, 'max_size').to_i.nonzero?

  # The most a request carrying one file of the column may weigh: the file
  # in base64 (a third larger) and room for the rest of the form
  def request_limit(model, col)
    max = max_size(model, col) || VueScaffold.config.attachment_max_size.to_i
    (max * 4 / 3) + 256 * 1024
  end

  # Whether the model may have file columns, from its schema and vs_config
  # alone (asked while its config is being built: never from that config).
  # (once a request: asked for every row's actions)
  def any?(model)
    VueScaffold.request_cache('attachments_any', model.name) do
      next true if model.columns_hash.values.any? { |c| c.type == :binary && !c.array }
      declared = (model.vs_config || {}).deep_stringify_keys['columns'] || {}
      declared.values.any? { |c| c.is_a?(Hash) && c['form_ui'].to_s == 'file' }
    end
  rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
    false
  end

  # The settings a file column gets in the model's config (model.rb).
  def configure(model, col, sql_column, config)
    options = (config['options'] ||= {})
    options['storage'] = sql_column.type == :binary ? 'binary' : 'base64'
    # the global limit, or a smaller one of the column's own
    limit = VueScaffold.config.attachment_max_size.to_i
    options['max_size'] = [ (options['max_size'] || limit).to_i, limit ].min
    config['ui'] ||= :file
    config['search_ui'] = :file # has a file, or none (never as text)
    config['sortable'] = config['sort_sql'].present? # only by what the app gives (having one: "picture IS NOT NULL"), never the bytes
  end

  # SQL for the file's size in bytes, for a file without its entry: read
  # from the stored value's header, never the file (base64: estimated from
  # its length, at most 2 bytes over; length() or right() would read all of
  # it in a UTF-8 database).
  def size_sql(model, col)
    column = "#{model.quoted_table_name}.#{model.connection.quote_column_name(col)}"
    columns(model).dig(col, 'storage') == 'binary' ? "octet_length(#{column})" : "(octet_length(#{column}) * 3 / 4)"
  end

  def size_alias(col) = "#{col}__vs_size"

  # Searches on a file's entry (Handler#file_search_condition): its name,
  # its type and its size, read from __vs_data__ (never the file; a file
  # without an entry has its size from the stored value's header).
  def entry_sql(model, col, key)
    conn = model.connection
    "(#{model.quoted_table_name}.#{conn.quote_column_name(VueScaffold::Auditable::COLUMN)} -> #{conn.quote(META)} -> #{conn.quote(col.to_s)} ->> #{conn.quote(key)})"
  end

  def size_search_sql(model, col)
    conn = model.connection
    entry = "(#{model.quoted_table_name}.#{conn.quote_column_name(VueScaffold::Auditable::COLUMN)} -> #{conn.quote(META)} -> #{conn.quote(col.to_s)} -> 'size')"
    "COALESCE(CASE WHEN jsonb_typeof(#{entry}) = 'number' THEN (#{entry})::text::numeric END, #{size_sql(model, col.to_s)})"
  end

  # Kinds of file a search offers ("Type is PDF"), by content type: prefixes
  # (image/...), types, and types a prefix leaves to another kind
  FILE_TYPES = {
    'image' => { prefixes: %w[image/] },
    'video' => { prefixes: %w[video/] },
    'audio' => { prefixes: %w[audio/] },
    'pdf' => { types: %w[application/pdf] },
    'text' => { prefixes: %w[text/], except: %w[text/csv text/rtf] },
    'document' => { types: %w[application/msword application/vnd.openxmlformats-officedocument.wordprocessingml.document
                              application/vnd.oasis.opendocument.text application/rtf text/rtf] },
    'spreadsheet' => { types: %w[application/vnd.ms-excel application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
                                 application/vnd.oasis.opendocument.spreadsheet text/csv] },
    'presentation' => { types: %w[application/vnd.ms-powerpoint application/vnd.openxmlformats-officedocument.presentationml.presentation
                                  application/vnd.oasis.opendocument.presentation] },
    'archive' => { types: %w[application/zip application/gzip application/x-gzip application/x-tar application/x-7z-compressed
                             application/vnd.rar application/x-rar-compressed application/x-bzip2 application/x-xz] }
  }.freeze

  # SQL true when the file's type is of that kind (nil: no such kind)
  def type_sql(model, col, kind)
    spec = FILE_TYPES[kind.to_s] or return nil
    conn = model.connection
    type = "lower(#{entry_sql(model, col, 'content_type')})"
    parts = Array(spec[:prefixes]).map { |prefix| "#{type} LIKE #{conn.quote("#{prefix}%")}" }
    parts << "#{type} IN (#{spec[:types].map { |t| conn.quote(t) }.join(', ')})" if spec[:types]
    sql = "(#{parts.join(' OR ')})"
    sql = "(#{sql} AND #{type} NOT IN (#{spec[:except].map { |t| conn.quote(t) }.join(', ')}))" if spec[:except]
    sql
  end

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
    if record.has_attribute?(col)
      bytes(record, col)&.bytesize
    elsif record.has_attribute?(size_alias(col))
      record[size_alias(col)]&.to_i
    end
  end

  # What a list, a form and the Properties view get for the file: its name,
  # type, size and download URL; nil when there is none.
  def info(record, col)
    size = size(record, col) # (the database's: a file written without its entry still shows)
    return nil if size.nil?
    meta = meta(record, col) || {}
    size = meta['size'].to_i if meta['size'].present? # exact (a base64 size from the database is estimated)
    content_type = meta['content_type'].presence || (detect(bytes(record, col), nil) if record.has_attribute?(col))
    {
      'filename' => meta['filename'].presence || filename(record, col, content_type),
      'content_type' => content_type,
      'size' => size,
      'url' => (url(record, col) if record.persisted?)
    }.compact
  end

  # Where the file is downloaded (and uploaded, removed) over HTTP:
  #   VueScaffold::Attachments.url(project, :contract)                # /admin/projects/<id>/attachment?column=contract
  #   VueScaffold::Attachments.url(project, :logo, inline: true)      # an image, for an <img src>
  #   VueScaffold::Attachments.url(project, :contract, public: true)  # anyone may download it (a signed link)
  #   VueScaffold::Attachments.url(project, :contract, public: true, expires_in: 1.day)
  # A public link carries a token signed with the app's secret key, for this
  # record's column only: whoever has it downloads the file, signed in or
  # not, with no permission check (uploads and removals still need them). It
  # lasts until it expires (expires_in:, expires_at:; none by default) or
  # the file's link secret is reset (reset_public_links), and serves the
  # column's file of the moment. No file: no public link (nil).
  def url(record, col, inline: false, public: false, expires_in: nil, expires_at: nil, locale: I18n.locale)
    token = public_token(record, col, expires_in: expires_in, expires_at: expires_at) if public
    return nil if public && token.nil?
    "#{record.class.vs_member_path('attachment', id: record.id, locale: locale)}?column=#{CGI.escape(col.to_s)}#{'&inline=1' if inline}#{"&token=#{token}" if token}"
  end

  # The token of a public link: the record's model, id and column and the
  # file's link secret, signed (nil: no file to link to)
  def public_token(record, col, expires_in: nil, expires_at: nil)
    secret = link_secret(record, col.to_s)
    return nil unless secret
    verifier.generate([ record.class.name, record.id.to_s, col.to_s, secret ], purpose: :vs_attachment, expires_in: expires_in, expires_at: expires_at)
  end

  # [model name, id, column, link secret] of a valid token (nil: forged,
  # altered or expired)
  def public_target(token)
    target = verifier.verified(token.to_s, purpose: :vs_attachment)
    target if target.is_a?(Array) && target.size == 4 && target.all? { |v| v.is_a?(String) }
  rescue ArgumentError
    nil
  end

  # Whether a token's link secret is still the file's
  def link_secret_valid?(record, col, secret)
    current = meta(record, col)&.dig(LINK_SECRET).to_s
    current.present? && ActiveSupport::SecurityUtils.secure_compare(current, secret.to_s)
  end

  def verifier
    @verifier ||= ActiveSupport::MessageVerifier.new(Rails.application.key_generator.generate_key('vue_scaffold attachment links', 32),
                                                     digest: 'SHA256', serializer: JSON, url_safe: true)
  end

  # Downloads stream a large bytea file in pieces of this size, each read
  # alone (substring): memory holds one piece, not the file
  STREAM_CHUNK = 1024 * 1024

  # The record without its files (their sizes in their place): what a
  # download loads before it reads the file itself
  def find_without_files(model, id)
    list_select(model.unscoped, model, columns(model).keys).find_by(model.primary_key => id)
  end

  def quoted_column(model, col) = "#{model.quoted_table_name}.#{model.connection.quote_column_name(col)}"

  # Part of a stored file (bytea: its bytes from offset; length nil: to the
  # end), or the whole of a base64 one, read from the row; nil if it changed
  # (lock_version) or is gone
  def fetch(model, id, col, offset: 0, length: nil, lock_version: nil)
    scope = model.unscoped.where(model.primary_key => id)
    scope = scope.where(model.locking_column => lock_version) if lock_version && model.locking_enabled?
    if columns(model).dig(col, 'storage') == 'binary'
      expression = length ? "substring(#{quoted_column(model, col)} from #{offset.to_i + 1} for #{length.to_i})" : quoted_column(model, col)
      scope.pick(Arel.sql(expression))&.b
    else
      text = scope.pick(Arel.sql(quoted_column(model, col)))
      text && (Base64.decode64(text) rescue nil)
    end
  end

  # Whether PostgreSQL keeps the value compressed (then a piece from its
  # middle is read by decompressing from its start: not streamed)
  def compressed?(model, id, col)
    model.unscoped.where(model.primary_key => id).pick(Arel.sql("pg_column_compression(#{quoted_column(model, col)})")).present?
  rescue ActiveRecord::StatementInvalid # (PostgreSQL before 14)
    true
  end

  # A download of a record loaded without its files: { 'filename',
  # 'content_type', 'size', and 'path' (the file in the disk cache, with
  # 'sha256'), 'data' (the file) or 'chunks' (an Enumerator of its pieces,
  # for a large uncompressed bytea) }, or nil (no file)
  def download(record, col)
    model = record.class
    size = size(record, col)
    return nil if size.nil?
    meta = meta(record, col) || {}
    if (path = cached(model, record.id, col, meta[DIGEST]))
      content_type = meta['content_type'].presence || detect(File.binread(path, 4096), nil)
      return { 'path' => path.to_s, DIGEST => meta[DIGEST], 'size' => File.size(path), 'content_type' => content_type,
               'filename' => meta['filename'].presence || filename(record, col, content_type) }
    end
    lock = record.try(:lock_version) if model.locking_enabled?
    content_type = meta['content_type'].presence
    content_type ||= detect(fetch(model, record.id, col, length: 4096), nil) if columns(model).dig(col, 'storage') == 'binary'
    file = { 'size' => size }
    if columns(model).dig(col, 'storage') == 'binary' && size > 2 * STREAM_CHUNK && !compressed?(model, record.id, col)
      id = record.id
      file['chunks'] = Enumerator.new do |out|
        offset = 0
        while offset < size
          piece = fetch(model, id, col, offset: offset, length: STREAM_CHUNK, lock_version: lock)
          break if piece.nil? || piece.empty? # changed or gone meanwhile: the download stops short
          out << piece
          offset += piece.bytesize
        end
      end
    else
      data = fetch(model, record.id, col)
      return nil unless data
      file['data'] = data
      file['size'] = data.bytesize
      content_type ||= detect(data, nil)
    end
    file.merge('content_type' => content_type, 'filename' => meta['filename'].presence || filename(record, col, content_type))
  end
  # The disk cache (config.attachment_cache_path): each file once, at
  # <folder>/ab/cd/<sha256>. A file comes from the database the first time
  # it is downloaded and is kept only when its bytes have that digest, so a
  # name in the cache always holds the file it names.
  #
  # The folder's real path, symlinks resolved: under Capistrano, tmp/cache
  # links to shared/tmp/cache, so the path (and X-Accel-Mapping) stays the
  # same from one release to the next.
  def cache_dir
    path = VueScaffold.config.attachment_cache_path
    path = defined?(Rails) && Rails.root ? Rails.root.join('tmp', 'cache', 'vue_scaffold_files') : nil if path == :default
    return nil if path.blank?
    CACHE_DIRS[path.to_s] ||= begin
      FileUtils.mkdir_p(path.to_s)
      Pathname.new(File.realpath(path.to_s))
    end
  rescue SystemCallError => e
    VueScaffold.config.logger&.warn("VueScaffold file cache: #{path}: #{e.message}")
    nil
  end
  CACHE_DIRS = Concurrent::Map.new

  def cache_path(digest)
    dir = cache_dir
    return nil unless dir && digest.to_s.match?(/\A\h{64}\z/)
    digest = digest.downcase
    dir.join(digest[0, 2], digest[2, 2], digest)
  end

  # The file's path in the cache, written there first if missing; nil when
  # there is no cache, no digest, or the bytes do not match it (then the
  # download comes from the database)
  def cached(model, id, col, digest)
    path = cache_path(digest) or return nil
    return path if path.file?
    write_cache(model, id, col, digest.downcase, path) ? path : nil
  rescue SystemCallError, IOError => e
    VueScaffold.config.logger&.warn("VueScaffold file cache: #{e.class}: #{e.message}")
    nil
  end

  # Written to a file of its own, then renamed into place (a download at the
  # same time never sees half a file); a large uncompressed bytea is read in
  # pieces, so the server holds one piece
  def write_cache(model, id, col, digest, path)
    FileUtils.mkdir_p(path.dirname)
    temp = path.dirname.join(".#{digest}.#{SecureRandom.hex(6)}.tmp")
    sha = Digest::SHA256.new
    File.open(temp, 'wb') do |out|
      if columns(model).dig(col, 'storage') == 'binary' && !compressed?(model, id, col)
        offset = 0
        loop do
          piece = fetch(model, id, col, offset: offset, length: STREAM_CHUNK)
          break if piece.nil? || piece.empty?
          out.write(piece)
          sha << piece
          offset += piece.bytesize
          break if piece.bytesize < STREAM_CHUNK
        end
      else
        data = fetch(model, id, col)
        return false unless data
        out.write(data)
        sha << data
      end
    end
    unless sha.hexdigest == digest
      VueScaffold.config.logger&.warn("VueScaffold file cache: #{model.name} #{id} #{col}: the file's digest is not the one in __vs_data__, sent from the database")
      return false
    end
    File.rename(temp, path)
    true
  ensure
    FileUtils.rm_f(temp) if temp
  end

  # Removes cached files written more than days ago (and files left half
  # written); a file still downloaded is written again. Returns the count.
  #   VueScaffold::Attachments.prune_cache!          # config.attachment_cache_days
  def prune_cache!(days = VueScaffold.config.attachment_cache_days)
    dir = cache_dir
    return 0 unless dir&.directory?
    cutoff = Time.now - days.to_f.days
    stale = Time.now - 1.day
    count = 0
    Dir.glob(dir.join('*', '*', '{*,.*.tmp}').to_s).each do |file|
      name = File.basename(file)
      next unless name.match?(/\A\h{64}\z/) || name.end_with?('.tmp')
      mtime = File.mtime(file) rescue next
      next unless mtime < (name.end_with?('.tmp') ? stale : cutoff)
      File.delete(file) rescue next
      count += 1
    end
    Dir.glob(dir.join('*', '*').to_s).each { |sub| Dir.rmdir(sub) rescue nil } # (only empty ones)
    Dir.glob(dir.join('*').to_s).each { |sub| Dir.rmdir(sub) rescue nil }
    count
  end

  # { 'data', 'filename', 'content_type', 'size' }, or nil
  #   file = VueScaffold::Attachments.read(project, :contract)
  #   send_data file['data'], filename: file['filename'], type: file['content_type']
  def read(record, col)
    col = col.to_s
    data = bytes(record, col)
    return nil unless data
    info(record, col).slice('filename', 'content_type', 'size').merge('data' => data)
  end

  # a name for a file kept without one
  def filename(record, col, content_type = nil)
    base = [ record.try(:to_label).to_s.parameterize.presence, col ].compact.join('-')
    extension = Marcel::Magic.new(content_type.to_s).extensions.first if content_type.present?
    extension ? "#{base}.#{extension}" : base
  end

  def detect(data, name) = data ? Marcel::MimeType.for(StringIO.new(data), name: name) : nil

  # An upload: a form's { 'filename', 'content_type', 'data' } (base64), or
  # a file of a multipart request (ActionDispatch::Http::UploadedFile).
  # :keep for the value the form was given (no data), :remove for null or ''.
  # With max: (bytes) a file larger is :too_large before it is read or
  # decoded.
  def upload(value, max: nil)
    if value.respond_to?(:read) && value.respond_to?(:original_filename) # an uploaded file
      return :too_large if max && value.respond_to?(:size) && value.size.to_i > max
      value.rewind if value.respond_to?(:rewind)
      return { 'filename' => File.basename(value.original_filename.to_s.tr('\\', '/')).first(255).presence, 'bytes' => value.read.to_s.b }
    end
    value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
    return :remove if value.nil? || value == ''
    return :keep unless value.is_a?(Hash) && value.key?('data')
    data = value['data'].to_s.sub(/\Adata:[^,]*,/, '') # a data URL's header, if sent
    return :too_large if max && (data.length * 3 / 4) - 2 > max # (its size from its length: never decoded)
    bytes = Base64.strict_decode64(data) rescue nil
    return :invalid unless bytes
    { 'filename' => File.basename(value['filename'].to_s.tr('\\', '/')).first(255).presence, 'bytes' => bytes }
  end

  # The message for an upload that may not go in, or nil.
  def refusal(model, col, upload)
    return I18n.t('scaffold.errors.files.invalid') if upload == :invalid
    return I18n.t('scaffold.errors.files.missing') if upload == :missing
    settings = columns(model)[col]
    max = settings['max_size'].to_i
    return I18n.t('scaffold.errors.files.too_large', size: ActiveSupport::NumberHelper.number_to_human_size(max)) if upload == :too_large
    return nil unless upload.is_a?(Hash)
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

  # Puts a file (or its removal) in the record, and its entry in __vs_data__
  # (no checks: the app's own code; save the record after):
  #   VueScaffold::Attachments.assign(record, 'contract', { 'filename' => 'terms.pdf', 'bytes' => data })
  #   VueScaffold::Attachments.assign(record, 'contract', params[:file])   # an uploaded file
  #   VueScaffold::Attachments.assign(record, 'contract', :remove)
  def assign(record, col, upload)
    col = col.to_s
    upload = upload(upload) unless upload.is_a?(Symbol) || (upload.is_a?(Hash) && upload.key?('bytes'))
    settings = columns(record.class)[col]
    return if upload == :keep || settings.nil?
    if upload == :remove
      record[col] = nil
      write_meta(record, col, nil)
      return
    end
    data = upload['bytes'].to_s.b
    record[col] = settings['storage'] == 'binary' ? data : Base64.strict_encode64(data)
    # a new file keeps the column's link secret, if it has one (its public
    # links serve the new file); one is made only for a public link
    secret = meta(record, col)&.dig(LINK_SECRET).presence
    write_meta(record, col, { 'filename' => upload['filename'].presence || filename(record, col, detect(data, nil)),
                              'content_type' => detect(data, upload['filename']), 'size' => data.bytesize,
                              DIGEST => Digest::SHA256.hexdigest(data), LINK_SECRET => secret }.compact)
  end

  # Column values in JSON (the audit trail, exports): bytea in base64 (its
  # bytes are not text; a file in a text column is base64 already), a range
  # as PostgreSQL writes it (Ruby's "1...11" would not read back)
  def json_value(model, col, value)
    return VueScaffold::Model.range_text(value) if value.is_a?(Range)
    value.is_a?(String) && binary?(model, col) ? Base64.strict_encode64(value.b) : value
  end

  # Attributes from JSON (the trail, an export) back as the columns take
  # them: bytea values decoded.
  def restore_attributes(model, attributes)
    return attributes unless attributes.is_a?(Hash)
    attributes.to_h do |col, value|
      [ col, value.is_a?(String) && binary?(model, col) ? (Base64.strict_decode64(value) rescue value) : value ]
    end
  end

  # A file as a restore's preview shows it: its name and size
  def describe(model, col, value, entry = nil)
    return nil if value.nil? || value == ''
    data = binary?(model, col) ? value.to_s.b : (Base64.decode64(value.to_s) rescue '')
    size = ActiveSupport::NumberHelper.number_to_human_size(data.bytesize)
    entry.is_a?(Hash) && entry['filename'].present? ? "#{entry['filename']} (#{size})" : size
  end

  def binary?(model, col) = model.columns_hash[col.to_s]&.type == :binary
end
