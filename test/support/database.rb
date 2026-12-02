# Creates the gem's test database afresh and migrates it before the app
# boots, each step in a process of its own (a process that boots before the
# database exists keeps stale schema state). Afresh on every run, as on CI:
# rows a run leaves behind (translations recorded on first lookup, settings
# seeded with an older description) would otherwise make snapshots pass
# here and fail on a new database.
dummy = File.expand_path('../dummy', __dir__)
rails = File.join(dummy, 'bin/rails')
env = { 'RAILS_ENV' => 'test' }
quiet = { out: File::NULL, err: File::NULL }
system(env, rails, 'db:drop', chdir: dummy, **quiet)
system(env, rails, 'db:create', chdir: dummy, **quiet)
system(env, rails, 'db:migrate', chdir: dummy, **quiet) or abort 'vue_scaffold tests: db:migrate of test/dummy failed (DB_HOST / DB_USERNAME / DB_PASSWORD?)'
