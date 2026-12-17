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
    assert_file 'vite.config.mts', /plugin-vue/, %r{VUE_SCAFFOLD_PATH\}/vite-plugin\.mjs}, /vueScaffold\(\)/
    assert_file 'config/vite.rb', %r{require 'vue_scaffold/vite'}, /VueScaffold::Vite\.configure/ # the gem's path, wherever Bundler installed it
    assert_file 'package.json' do |content|
      json = JSON.parse(content)
      assert_not json['dependencies'].key?('vue_scaffold') # the client comes from the gem, not npm
      assert json['dependencies'].key?('vue') && json['dependencies'].key?('@tiptap/vue-3') # its peers
      assert_equal '^8.0.0', json['devDependencies']['vite']
      assert json['devDependencies'].key?('@vitejs/plugin-vue')
    end
    assert_file 'config/vite.json' do |content|
      assert_empty JSON.parse(content)['all']['watchAdditionalPaths'] # (VueScaffold::Vite watches the gem)
    end
  end

  test "an app's own config/vite.rb gets the two lines; an earlier setup's file: dependency goes" do
    write 'config/vite.rb', "ViteRuby.env['MINE'] = '1'\n"
    write 'package.json', JSON.pretty_generate('dependencies' => { 'vue_scaffold' => 'file:../vue_scaffold' })
    output = run_generator %w[--skip-npm]
    assert_file 'config/vite.rb', /ViteRuby.env\['MINE'\]/, /VueScaffold::Vite\.configure/
    assert_match 'vue_scaffold file:../vue_scaffold', output
    assert_file 'package.json' do |content|
      assert_not JSON.parse(content)['dependencies'].key?('vue_scaffold')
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

  test "an app's own User and other existing files are left alone" do
    write 'app/models/user.rb', "class User < ApplicationRecord\nend\n"
    write 'config/initializers/session_store.rb', "Rails.application.config.session_store :cookie_store\n"
    output = run_generator %w[--skip-npm]
    assert_file 'app/models/user.rb', "class User < ApplicationRecord\nend\n" # not the gem's: untouched
    assert_match 'session_store :active_record_store', output
  end
end
