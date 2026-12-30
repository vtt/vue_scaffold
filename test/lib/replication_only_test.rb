require 'test_helper'
require 'open3'
require_relative '../replication/harness'

# The replication alone (require: 'vue_scaffold/replication_only'): an app as
# identity-server is (test/lib/replication_only/app.rb), booted in processes
# of its own, gets the replication's parts and nothing of the admin platform;
# two such apps' databases made a cluster with its tasks (setup, init, join,
# run) replicate.
class ReplicationOnlyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  DIR = File.expand_path('replication_only', __dir__)
  LIB = File.expand_path('../../lib', __dir__)
  ROLE = 'vs_replication_only_test' # (its own: the server's vs_peer, if any, is left alone)
  PASSWORD = 'replication-only-test-peer-password-0123456789'

  def app(script, *args, env: {})
    Open3.capture3({ 'RAILS_ENV' => 'test' }.merge(env), RbConfig.ruby, '-I', LIB, File.join(DIR, script), *args)
  end

  def facts
    @facts ||= begin
      out, err, status = app('boot.rb')
      assert status.success?, "the app didn't boot: #{err}"
      JSON.parse(out.lines.last)
    end
  end

  test 'nothing of the admin platform: no engine, vite, session store, ActionCable, routes, helpers, migration or translations' do
    assert facts['replication_only']
    assert_equal({ 'engine' => nil, 'vite' => nil, 'session_store' => nil, 'cable' => nil, 'import' => nil, 'jwt' => nil, 'rotp' => nil,
                   'view_helper' => nil, 'routes' => false }, facts['loaded'])
    assert_empty facts['migrations'].grep(/vue_scaffold/)
    assert_empty facts['locales']
    assert_not facts['scaffold_macro']
  end

  test "the app's own: its cookie sessions, its languages, its ApplicationController (Rails' callbacks alone), its 404s" do
    assert_equal 'ActionDispatch::Session::CookieStore', facts['session_store']
    assert_equal %w[en vi], facts['available_locales']
    assert_equal({ 'ancestors' => [], 'callbacks' => %w[verify_authenticity_token verify_same_origin_request],
                   'rescues' => %w[VueScaffold::Replication::NotExclusive VueScaffold::Replication::PrimaryLost] }, facts['controller'])
    assert_equal 404, facts['record_not_found'], 'a RecordNotFound in the app: still its 404'
  end

  test "the replication's parts: health endpoint, declarations, jobs" do
    assert_equal [ 'VueScaffold::Replication::Health' ], facts['middleware']
    assert facts['macros']
    assert facts['jobs']
  end

  test 'the replication tasks and the db:migrate hooks, none of the admin tasks' do
    %w[setup attach init join rejoin run status check prune capture_off].each { |task| assert_includes facts['tasks'], "vue_scaffold:replication:#{task}" }
    assert_includes facts['tasks'], 'vue_scaffold:jobs:schedules' # (the deploy's join step runs it; found missing deploying identity-server)
    assert_empty facts['tasks'].grep_v(/\Avue_scaffold:replication:/) - [ 'vue_scaffold:jobs:schedules' ]
    assert_includes facts['migrate_prerequisites'], 'vue_scaffold:replication:capture_off'
  end

  test "alert emails: the gem's templates, from noreply@ the mailer's host, under the app's name" do
    assert_equal [ 'noreply@id.example.org' ], facts['mail']['from']
    assert_equal '[Replication Only App] Replication check on hel1: 1 alert(s)', facts['mail']['subject']
    assert_includes facts['mail']['text'], 'Alert: peer fal1 unreachable'
    assert_includes facts['mail']['text'], 'rake vue_scaffold:replication:status'
  end

  test "the health endpoint leaves the app's errors and answers to it" do
    assert_equal({ 'raised' => 'the app', 'not_found' => 404 }, facts['health'])
  end

  # ---- a cluster of two such apps, made with their tasks ----

  test 'setup and init on one, join from a copy on the other, run on both: rows replicate both ways; admin holds only replication tables' do
    dbs = %w[vs_replication_only_a vs_replication_only_b]
    dbs.each { |db| H.drop(db) }
    H.admin.execute("CREATE DATABASE #{dbs[0]}")
    first = VueScaffold::Replication::Sql.connect(H.conninfo(dbs[0]))
    first.execute('CREATE TABLE public.items (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL)')
    first.execute("INSERT INTO public.items (name) VALUES ('before')")
    port = H.server[:port] || 5432
    roots = dbs.each_with_index.map do |db, i|
      Dir.mktmpdir("vs-replication-only-#{i}").tap do |root|
        FileUtils.mkdir_p(File.join(root, 'config'))
        File.write(File.join(root, 'config/database.yml'),
                   { 'test' => { 'adapter' => 'postgresql', 'database' => db }.merge(H.server.slice(:host, :port, :user, :password).transform_keys { |k| k == :user ? 'username' : k.to_s }) }.to_yaml)
        File.write(File.join(root, 'config/replication.yml'),
                   { 'test' => { 'node' => %w[a b][i], 'address' => "127.0.0.1:#{port}/#{db}", 'password' => PASSWORD,
                                 'seeds' => i.zero? ? [] : [ "127.0.0.1:#{port}/#{dbs[0]}" ], 'alerts' => { 'to' => [] } } }.to_yaml)
      end
    end
    env = ->(i) { { 'VS_RO_ROOT' => roots[i], 'VS_RO_ROLE' => ROLE, 'WAIT' => '60s' } }
    out, err, status = app('rake.rb', 'vue_scaffold:replication:setup', 'vue_scaffold:replication:init', env: env.(0))
    assert status.success?, "setup and init: #{out}#{err}"
    assert_match(/a: the first node/, out)
    # b: a copy of a's (the history left out), joined through a
    dump = File.join(roots[1], 'a.dump')
    system('pg_dump', '-Fc', *VueScaffold::Replication.copy_skip_data.map { |t| "--exclude-table-data=#{t}" }, '-f', dump, '-d', H.conninfo(dbs[0]), exception: true)
    H.admin.execute("CREATE DATABASE #{dbs[1]}")
    system('pg_restore', '--no-owner', '--exit-on-error', '-d', H.conninfo(dbs[1]), dump, exception: true)
    out, err, status = app('rake.rb', 'vue_scaffold:replication:join', env: env.(1))
    assert status.success?, "join: #{out}#{err}"
    second = VueScaffold::Replication::Sql.connect(H.conninfo(dbs[1]))
    runners = [ 0, 1 ].map do |i|
      Process.spawn({ 'RAILS_ENV' => 'test' }.merge(env.(i)), RbConfig.ruby, '-I', LIB, File.join(DIR, 'rake.rb'), 'vue_scaffold:replication:run',
                    out: File.join(roots[i], 'run.log'), err: %i[child out])
    end
    arrives = lambda do |conn, name|
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 90
      until conn.select_value("SELECT count(*) FROM public.items WHERE name = #{conn.quote(name)}").to_i == 1
        flunk "#{name} not replicated in 90s: #{roots.map { |r| File.read(File.join(r, 'run.log')).lines.last(5).join }.join("\n---\n")}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 1
      end
    end
    first.execute("INSERT INTO public.items (name) VALUES ('from a')")
    arrives.(second, 'from a')
    second.execute("INSERT INTO public.items (name) VALUES ('from b')")
    arrives.(first, 'from b')
    [ first, second ].each do |conn|
      tables = conn.select_values("SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'admin' AND c.relkind IN ('r', 'p')")
      assert_operator tables.size, :>, 10
      assert_empty tables.grep_v(/\Avs_/), "admin: replication's tables alone, none of the platform's (#{tables.grep_v(/\Avs_/).join(', ')})"
    end
  ensure
    runners&.each do |pid|
      Process.kill('TERM', pid) rescue nil
      Process.wait(pid) rescue nil
    end
    [ first, second ].each { |conn| conn&.close }
    dbs&.each { |db| H.drop(db) }
    H.admin.execute("DROP ROLE IF EXISTS #{ROLE}")
    roots&.each { |root| FileUtils.rm_rf(root) }
  end
end
