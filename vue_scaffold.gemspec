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
    'bug_tracker_uri' => "#{spec.homepage}/issues",
    'rubygems_mfa_required' => 'true' # publishing needs a one-time code
  }
  spec.files       = Dir['{app,config,db,lib,frontend}/**/*', 'package.json', 'README.md', 'MIT-LICENSE']
  spec.required_ruby_version = '>= 3.3' # SecureRandom.uuid_v7 (audit ids)

  spec.add_dependency 'rails', '>= 8.1'
  spec.add_dependency 'activerecord-import'
  spec.add_dependency 'activerecord-session_store' # sessions in admin.sessions (the socket reads them)
  spec.add_dependency 'bcrypt', '~> 3.1'   # has_secure_password
  spec.add_dependency 'jwt'                # single sign-on id tokens
  spec.add_dependency 'rotp'               # one-time login codes
  spec.add_dependency 'vite_rails', '~> 3.0'
end
