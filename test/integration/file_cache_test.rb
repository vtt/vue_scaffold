require 'test_helper'

# Downloads from the disk cache (config.attachment_cache_path): a file is
# read from the database once, kept under its SHA-256 and sent from disk
# after (send_file: nginx with X-Accel-Redirect); still authorized each
# time; its digest the ETag; never a file whose bytes are not that digest.
class FileCacheTest < ScaffoldTestCase
  PDF = "%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n".b

  def project = data[:project]
  def path(record = project, **options) = VueScaffold::Attachments.url(record, :brief, **options)
  def digest(bytes) = Digest::SHA256.hexdigest(bytes)
  def cached(bytes) = VueScaffold::Attachments.cache_path(digest(bytes))

  def attach(bytes, name = 'brief.pdf')
    VueScaffold::Attachments.assign(project, :brief, { 'filename' => name, 'bytes' => bytes })
    project.save!
  end

  # the queries reading the file's bytes (the whole column, or a piece)
  def file_reads
    reads = 0
    counter = ->(*, payload) { reads += 1 if payload[:sql].to_s.match?(/SELECT\s+("projects"\.)?"brief"\b|substring\(/) }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { yield }
    reads
  end

  test 'uploads keep the digest; the first download writes the file to the cache, later ones read only the disk' do
    sign_in(data.admin)
    bytes = PDF + SecureRandom.hex(8)
    attach(bytes)
    assert_equal digest(bytes), project.reload.__vs_data__.dig('files', 'brief', 'sha256')
    FileUtils.rm_f(cached(bytes))
    assert_operator file_reads { get path }, :>=, 1
    assert_equal [ bytes, 'application/pdf', %("#{digest(bytes)}"), %w[no-cache private] ], [ response.body.b, response.media_type, response.headers['ETag'], response.headers['Cache-Control'].split(/,\s*/).sort ]
    assert_match(/attachment; filename="brief.pdf"/, response.headers['Content-Disposition'])
    assert_equal bytes, File.binread(cached(bytes))
    assert_equal 0, file_reads { get path }
    assert_equal bytes, response.body.b
  end

  test 'a browser that has the file gets 304; one no longer allowed gets nothing' do
    sign_in(data.admin)
    attach(PDF)
    get path
    get path, headers: { 'If-None-Match' => response.headers['ETag'] }
    assert_equal [ 304, '' ], [ response.status, response.body ]
    reset! # (signed out)
    get path, headers: { 'If-None-Match' => %("#{digest(PDF)}") }
    assert_not_equal 304, response.status
    assert_not_equal PDF, response.body.b
  end

  test 'nginx sends it when Rails is set up for X-Accel-Redirect' do
    attach(PDF)
    dir = VueScaffold::Attachments.cache_dir.to_s
    # config.action_dispatch.x_sendfile_header = 'X-Accel-Redirect', nginx sending X-Accel-Mapping
    app = Rack::Sendfile.new(Rails.application, 'X-Accel-Redirect')
    response = Rack::MockRequest.new(app).get(path(public: true), 'HTTP_X_ACCEL_MAPPING' => "#{dir}/=/_vs_files/", 'HTTP_HOST' => 'www.example.com')
    d = digest(PDF)
    assert_equal [ 200, "/_vs_files/#{d[0, 2]}/#{d[2, 2]}/#{d}", '' ], [ response.status, response.headers['x-accel-redirect'], response.body ]
    assert_equal 'application/pdf', response.headers['content-type']
  end

  test 'a large file is written to the cache in pieces' do
    sign_in(data.admin)
    big = SecureRandom.random_bytes(3 * 1024 * 1024 + 5) # random: PostgreSQL keeps it uncompressed
    attach(big, 'big.bin')
    FileUtils.rm_f(cached(big))
    pieces = 0
    counter = ->(*, payload) { pieces += 1 if payload[:sql].to_s.include?('substring(') }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { get path }
    assert_equal big, response.body.b
    assert_operator pieces, :>=, 4
    assert_equal big, File.binread(cached(big))
  end

  test 'a digest that is not the file: sent from the database, nothing cached' do
    sign_in(data.admin)
    attach(PDF)
    other = 'another file entirely'.b
    data_column = project.__vs_data__.deep_dup
    data_column['files']['brief']['sha256'] = digest(other) # (the app wrote the entry wrong)
    project.update_columns(__vs_data__: data_column)
    FileUtils.rm_f(cached(other))
    get path
    assert_equal PDF, response.body.b
    assert_not cached(other).exist?
  end

  test 'a copied entry (a restore, an import) takes its digest from the file, never the copy' do
    attach(PDF)
    forged = { 'filename' => 'x.pdf', 'content_type' => 'application/pdf', 'size' => 1, 'sha256' => digest('secret of another record') }
    VueScaffold::Attachments.write_copied_meta(project, 'brief', forged)
    assert_equal [ digest(PDF), PDF.bytesize, 'x.pdf' ], project.__vs_data__['files']['brief'].values_at('sha256', 'size', 'filename')
  end

  test 'public links come from the cache too' do
    attach(PDF)
    get path(public: true)
    assert_equal [ PDF, %("#{digest(PDF)}") ], [ response.body.b, response.headers['ETag'] ]
  end

  test 'pruning removes files written more than attachment_cache_days ago, and half-written ones' do
    attach(PDF)
    VueScaffold::Attachments.download(VueScaffold::Attachments.find_without_files(Project, project.id), 'brief')
    old = cached(PDF)
    fresh_bytes = 'fresh'.b
    fresh = VueScaffold::Attachments.cache_path(digest(fresh_bytes))
    FileUtils.mkdir_p(fresh.dirname)
    File.binwrite(fresh, fresh_bytes)
    half = old.dirname.join(".#{digest(PDF)}.abc.tmp")
    File.binwrite(half, 'x')
    File.utime(Time.now - 91.days, Time.now - 91.days, old)
    File.utime(Time.now - 2.days, Time.now - 2.days, half)
    assert_equal 2, VueScaffold::Attachments.prune_cache!(90)
    assert_equal [ false, false, true ], [ old.exist?, half.exist?, fresh.exist? ]
    get path(public: true) # downloaded again: written again
    assert old.exist?
  end
end
