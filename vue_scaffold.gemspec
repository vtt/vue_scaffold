require_relative 'lib/vue_scaffold/version'

Gem::Specification.new do |spec|
  spec.name        = 'vue_scaffold'
  spec.version     = VueScaffold::VERSION
  spec.summary     = 'Model-driven CRUD scaffolding, authorization, audit trail and a Vue 3 client over ActionCable for Rails'
  spec.description = 'Declare scaffold configuration on your models; VueScaffold serves list/search/forms/CRUD/batch/recycle-bin ' \
                     'actions with per-action authorization (self/descendants permissions), audit history and comments.'
  spec.authors     = [ 'Tin Vo' ]
  spec.license     = 'MIT'
  spec.homepage    = 'https://github.com/vtt/vue_scaffold'
  spec.metadata    = {
    'source_code_uri' => "#{spec.homepage}/tree/main",
    'documentation_uri' => "#{spec.homepage}#readme",
    'changelog_uri' => "#{spec.homepage}/blob/main/CHANGELOG.md",
    'bug_tracker_uri' => "#{spec.homepage}/issues",
    'rubygems_mfa_required' => 'true' # publishing needs a one-time code
  }
  spec.files       = Dir['{app,config,db,lib,frontend,docs}/**/*', 'package.json', 'vite-plugin.mjs', 'README.md', 'CHANGELOG.md', 'MIT-LICENSE']
  spec.required_ruby_version = '>= 3.3' # SecureRandom.uuid_v7 (audit ids)

  # Lower bounds: the versions the test suite runs on (vite_rails: 3.0); upper: the next major.
  spec.add_dependency 'rails', '>= 8.1', '< 9'
  spec.add_dependency 'json', '>= 2.10'                       # JSON::Fragment: replicated values sent as written
  spec.add_dependency 'activerecord-import', '~> 3.0'         # bulk inserts (audit entries, translations)
  spec.add_dependency 'activerecord-session_store', '~> 2.3'  # sessions in admin.sessions (the socket reads them)
  spec.add_dependency 'bcrypt', '~> 3.1'                      # has_secure_password
  spec.add_dependency 'marcel', '~> 1.0'                      # file types from their bytes (file columns)
  spec.add_dependency 'jwt', '~> 3.3'                         # single sign-on id tokens (JWKS)
  spec.add_dependency 'rotp', '~> 6.4'                        # one-time login codes
  spec.add_dependency 'rqrcode_core', '~> 2.0'                # one-time password QR codes on the sign-in pages
  spec.add_dependency 'webauthn', '~> 3.5'                    # passkeys (WebAuthn): registration and sign-in ceremonies
  spec.add_dependency 'vite_rails', '~> 3.0'
end
