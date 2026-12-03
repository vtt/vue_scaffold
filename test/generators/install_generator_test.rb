require 'test_helper'
require 'rails/generators/test_case'
require 'generators/vue_scaffold/install/install_generator'

# vue_scaffold:install on an app that looks like a fresh Rails app with
# vite_rails installed (npm is not run).
class InstallGeneratorTest < Rails::Generators::TestCase
  tests VueScaffold::Generators::InstallGenerator
  destination Rails.root.join('tmp/generators/install')

  setup do
    prepare_destination
    write 'app/controllers/application_controller.rb', "class ApplicationController < ActionController::Base\n  allow_browser versions: :modern\nend\n"
    write 'config/routes.rb', "Rails.application.routes.draw do\n  get \"up\" => \"rails/health#show\"\nend\n"
    write 'config/vite.json', JSON.pretty_generate('all' => { 'sourceCodeDir' => 'app/frontend', 'watchAdditionalPaths' => [] })
    write 'vite.config.ts', "import { defineConfig } from 'vite'\nimport RubyPlugin from 'vite-plugin-ruby'\n\nexport default defineConfig({\n  plugins: [\n    RubyPlugin(),\n  ],\n})\n"
    write 'package.json', JSON.pretty_generate('private' => true, 'devDependencies' => { 'vite' => '^8.0.0' })
    write 'app/mailers/application_mailer.rb', "class ApplicationMailer < ActionMailer::Base\nend\n"
    write 'config/application.rb', "module Freshapp\n  class Application < Rails::Application\n    config.load_defaults 8.1\n  end\nend\n"
  end

  def gem_root = File.expand_path('../..', __dir__)
  # (the test app sits inside the gem's own folders: neither inside the gem
  # nor beside it, so its path is absolute)
  def local_gem_path = File.realpath(gem_root)

  # as an installed gem: its folder under a gem directory
  def as_installed_gem
    original = Gem.method(:path)
    parent = File.dirname(File.realpath(gem_root))
    Gem.define_singleton_method(:path) { [ parent ] }
    yield
  ensure
    Gem.define_singleton_method(:path, original)
  end

  def write(path, content)
    full = File.join(destination_root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  test 'sets up an app' do
    run_generator %w[--skip-npm]

    %w[user group membership permission session audit comment configuration language translation menu help].each do |name|
      assert_no_file "app/models/#{name}.rb" # the gem's models are its own (VueScaffold::User, ...)
    end
    assert_file 'config/initializers/vue_scaffold.rb', /config.layout = 'scaffold'/, /config.parent_mailer = 'ApplicationMailer'/, /config.dashboard/
    assert_file 'config/initializers/session_store.rb', /session_store :active_record_store/
    assert_file 'config/application.rb', /config.active_record.schema_format = :sql/ # the admin schema: db/structure.sql
    assert_file 'app/controllers/application_controller.rb', /include VueScaffold::RequestContext/, /include VueScaffold::OriginCheck/, /allow_browser/
    assert_file 'app/channels/application_cable/connection.rb', /include VueScaffold::Connection/
    assert_file 'config/routes.rb' do |routes|
      assert_match(/^  vue_scaffold do$/, routes)
      assert_match 'get "up"', routes
    end
    assert_file 'app/views/layouts/scaffold.html.erb', /<html data-vs-theme="<%= vue_scaffold_theme %>">/, /<%= vue_scaffold_meta_tags %>/, /<%= vite_javascript_tag 'scaffold' %>/
    assert_file 'app/frontend/entrypoints/scaffold.js', /mountVueScaffold/
    assert_no_file 'vite.config.ts'
    assert_file 'vite.config.mts', /plugin-vue/, /dedupe: \['vue', 'axios', '@rails\/actioncable'\]/, /preserveSymlinks: true/
    assert_file 'package.json' do |content|
      json = JSON.parse(content)
      assert_equal "file:#{local_gem_path}", json['dependencies']['vue_scaffold'] # a local checkout elsewhere: its absolute path (a relative one breaks when the app moves)
      assert json['dependencies'].key?('vue') && json['dependencies'].key?('@tiptap/vue-3')
      assert_equal '^8.0.0', json['devDependencies']['vite']
      assert json['devDependencies'].key?('@vitejs/plugin-vue')
    end
    assert_file 'config/vite.json' do |content|
      assert_includes JSON.parse(content)['all']['watchAdditionalPaths'], "#{local_gem_path}/frontend/**/*" # its client rebuilds the app's
    end
  end

  test 'an installed gem: an absolute path, nothing to watch' do
    as_installed_gem { run_generator %w[--skip-npm] }
    assert_file 'package.json' do |content|
      assert_equal "file:#{File.realpath(gem_root)}", JSON.parse(content)['dependencies']['vue_scaffold']
    end
    assert_file 'config/vite.json' do |content|
      assert_empty JSON.parse(content)['all']['watchAdditionalPaths']
    end
  end

  test 'running it again changes nothing' do
    run_generator %w[--skip-npm]
    before = Dir[File.join(destination_root, '**/*')].select { |f| File.file?(f) }.to_h { |f| [ f, File.read(f) ] }
    output = run_generator %w[--skip-npm]
    after = Dir[File.join(destination_root, '**/*')].select { |f| File.file?(f) }.to_h { |f| [ f, File.read(f) ] }
    assert_equal before, after
    assert_no_match(/^\s*(create|insert|force)\s/, output) # (the status column)
  end

  test "files the app already has are kept, never overwritten" do
    write 'config/initializers/vue_scaffold.rb', "# changed by the app\n"
    write 'app/views/layouts/scaffold.html.erb', "<!-- the app's -->\n"
    output = run_generator %w[--skip-npm]
    assert_file 'config/initializers/vue_scaffold.rb', "# changed by the app\n"
    assert_file 'app/views/layouts/scaffold.html.erb', "<!-- the app's -->\n"
    assert_match(/skip.*config\/initializers\/vue_scaffold.rb/, output)
  end

  test 'a gem beside the app: a relative path' do
    beside = File.join(File.dirname(File.realpath(destination_root)), 'vue_scaffold')
    generator = generator_class.new([], {}, destination_root: destination_root)
    generator.define_singleton_method(:gem_root) { beside }
    FileUtils.mkdir_p(beside)
    assert_equal '../vue_scaffold', generator.send(:gem_path_in_app)
  ensure
    FileUtils.rm_rf(beside) if beside
  end

  test 'after a gem upgrade, package.json follows the gem to its new folder' do
    write 'package.json', JSON.pretty_generate('dependencies' => { 'vue_scaffold' => 'file:/gems/vue_scaffold-0.0.9' })
    output = as_installed_gem { run_generator %w[--skip-npm] }
    assert_match 'vue_scaffold file:/gems/vue_scaffold-0.0.9 ->', output
    assert_file 'package.json' do |content|
      assert_equal "file:#{File.realpath(gem_root)}", JSON.parse(content)['dependencies']['vue_scaffold'] # the gem's (new) folder
    end
  end

  test "an app's own User and other existing files are left alone" do
    write 'app/models/user.rb', "class User < ApplicationRecord\nend\n"
    write 'config/initializers/session_store.rb', "Rails.application.config.session_store :cookie_store\n"
    output = run_generator %w[--skip-npm]
    assert_file 'app/models/user.rb', "class User < ApplicationRecord\nend\n" # not the gem's: untouched
    assert_match 'session_store :active_record_store', output
  end
end
