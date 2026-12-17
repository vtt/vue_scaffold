require 'json'
require 'rails/generators'

module VueScaffold
  module Generators
    # Sets a Rails app up for VueScaffold:
    #
    #   bin/rails generate vue_scaffold:install
    #
    # Creates the initializer, the scaffold layout
    # and JavaScript entry point; wires the base controller, the ActionCable
    # connection and the routes; the client's Vite setup: config/vite.rb (the
    # gem's path, wherever Bundler installed it), vite.config (the gem's
    # plugin) and its peer dependencies in package.json. Safe to run again:
    # steps already done are skipped.
    class InstallGenerator < Rails::Generators::Base
      source_root File.expand_path('templates', __dir__)

      desc 'Install VueScaffold: initializer, routes, layout, client and Vite setup (its models are its own: VueScaffold::User, ...).'

      class_option :skip_frontend, type: :boolean, default: false, desc: 'Skip the layout, entry point, package.json and Vite changes'
      class_option :skip_npm, type: :boolean, default: false, desc: 'Do not run npm install'

      def create_initializer
        keep_or_template 'initializer.rb.tt', 'config/initializers/vue_scaffold.rb'
      end

      # The gem's tables live in their own PostgreSQL schema (admin), which
      # db/schema.rb leaves out: the test database (and db:schema:load) needs
      # db/structure.sql.
      def setup_schema_format
        path = 'config/application.rb'
        return say_status(:skip, "#{path} not found; set config.active_record.schema_format = :sql", :yellow) unless exist?(path)
        return say_status(:identical, "#{path} (schema_format)", :blue) if read(path).match?(/schema_format\s*=\s*:sql/)
        if read(path).match?(/schema_format\s*=/)
          return say_status(:manual, "#{path}: VueScaffold needs config.active_record.schema_format = :sql (its tables are in the admin schema, which db/schema.rb leaves out)", :red)
        end
        inject_into_class path, 'Application', <<~RUBY.indent(4)
          # db/structure.sql: VueScaffold's tables are in their own PostgreSQL
          # schema (admin), which db/schema.rb would leave out
          config.active_record.schema_format = :sql
        RUBY
      end

      # Sessions in the database (admin.sessions): the socket authenticates from them.
      def setup_session_store
        path = 'config/initializers/session_store.rb'
        if !exist?(path)
          create_file path, "# VueScaffold keeps sessions in admin.sessions; the WebSocket authenticates from them.\nRails.application.config.session_store :active_record_store, key: '_#{app_name.underscore}_session'\n"
        elsif read(path).include?('active_record_store')
          say_status :identical, path, :blue
        else
          say_status :manual, "#{path}: VueScaffold needs `Rails.application.config.session_store :active_record_store, key: '...'`", :red
        end
      end

      def setup_application_controller
        path = 'app/controllers/application_controller.rb'
        return say_status(:skip, "#{path} not found; include VueScaffold::RequestContext and VueScaffold::OriginCheck in your base controller", :yellow) unless exist?(path)
        return say_status(:identical, path, :blue) if read(path).include?('VueScaffold::RequestContext')
        inject_into_class path, 'ApplicationController', <<~RUBY.indent(2)
          # current user, locale and per-request audit data (VueScaffold)
          include VueScaffold::RequestContext
          # state-changing requests must come from this site (instead of CSRF tokens)
          include VueScaffold::OriginCheck
        RUBY
        # the Origin check replaces Rails' token check for JSON/XHR requests
        gsub_file path, /^\s*protect_from_forgery.*\n/, ''
      end

      def setup_cable_connection
        template 'channel.rb.tt', 'app/channels/application_cable/channel.rb' unless exist?('app/channels/application_cable/channel.rb')
        path = 'app/channels/application_cable/connection.rb'
        if !exist?(path)
          template 'connection.rb.tt', path
        elsif read(path).include?('VueScaffold::Connection')
          say_status :identical, path, :blue
        else
          inject_into_class path, 'Connection', "    # authenticates sockets from the session cookie (VueScaffold)\n    include VueScaffold::Connection\n"
        end
      end

      def setup_routes
        path = 'config/routes.rb'
        return say_status(:identical, path, :blue) if read(path).match?(/^\s*vue_scaffold\b/)
        route_block = <<~RUBY.indent(2)
          # the gem's screens under config.mount_path (/admin): dashboard, login/logout, SSO,
          # password reset, downloads; its WebSocket at config.cable_path (/admin/ws)
          vue_scaffold do
            # your own HTTP routes for your screens (uploads) go here
          end
        RUBY
        inject_into_file path, route_block, after: /\.routes\.draw do\s*\n/
      end

      def setup_layout_and_entrypoint
        return if options[:skip_frontend]
        ensure_vite_installed
        keep_or_template 'scaffold.html.erb.tt', 'app/views/layouts/scaffold.html.erb'
        keep_or_template 'scaffold.js.tt', File.join(vite_source_dir, entrypoints_dir, 'scaffold.js')
      end

      def setup_vite_config
        return if options[:skip_frontend]
        # the gem's path for Vite (VueScaffold::Vite: wherever Bundler installed it)
        rb = 'config/vite.rb'
        if !exist?(rb)
          template 'vite.rb.tt', rb
        elsif read(rb).include?('VueScaffold::Vite.configure')
          say_status :identical, rb, :blue
        else
          append_to_file rb, "\n# VueScaffold's client from the gem, wherever Bundler installed it\nrequire 'vue_scaffold/vite'\nVueScaffold::Vite.configure\n"
        end
        path = %w[vite.config.mts vite.config.ts vite.config.mjs vite.config.js].find { |f| exist?(f) }
        if path.nil?
          template 'vite.config.mts.tt', 'vite.config.mts'
        elsif read(path).include?('plugin-vue') && read(path).include?('vite-plugin.mjs')
          say_status :identical, path, :blue
        elsif default_vite_config?(read(path))
          remove_file path
          template 'vite.config.mts.tt', 'vite.config.mts'
        else
          say_status :manual, "#{path}: add the Vue plugin (@vitejs/plugin-vue) and VueScaffold's: `const { default: vueScaffold } = await import(pathToFileURL(`${process.env.VUE_SCAFFOLD_PATH}/vite-plugin.mjs`).href)`, then vueScaffold() in plugins (#{File.join(gem_root, 'lib/generators/vue_scaffold/install/templates/vite.config.mts.tt')})", :red
        end
      end

      def setup_package_json
        return if options[:skip_frontend]
        json = exist?('package.json') ? JSON.parse(read('package.json')) : { 'name' => app_name, 'private' => true, 'type' => 'module' }
        gem_package = JSON.parse(File.read(File.join(gem_root, 'package.json')))
        dependencies = (json['dependencies'] ||= {})
        dev_dependencies = (json['devDependencies'] ||= {})
        before = JSON.generate(json)
        # the client itself comes from the gem (config/vite.rb), not npm: an
        # earlier setup's file: dependency goes
        if (old = dependencies.delete('vue_scaffold'))
          say_status :remove, "package.json: vue_scaffold #{old} (the client comes from the gem now: config/vite.rb)", :green
        end
        gem_package.fetch('peerDependencies', {}).each { |name, version| dependencies[name] ||= version }
        { '@vitejs/plugin-vue' => '^6.0.0', 'sass-embedded' => '^1.93.0' }.each { |name, version| dev_dependencies[name] ||= version unless dependencies.key?(name) }
        if JSON.generate(json) == before
          say_status :identical, 'package.json', :blue
        else
          create_file 'package.json', "#{JSON.pretty_generate(json)}\n", force: true
        end
      end

      def install_npm_packages
        return if options[:skip_frontend] || options[:skip_npm]
        in_root { run 'npm install' }
      end

      def show_next_steps
        say <<~TEXT

          VueScaffold is installed. Next:

            bin/rails db:create db:migrate       # creates the platform tables (schema "admin") and db/structure.sql
            bin/rails vue_scaffold:admin         # creates the first admin (prints a password)
            bin/rails server                     # (bin/vite dev in a second terminal: hot reload)

          Then give a model a screen:

            class Project < ApplicationRecord
              scaffold
              def to_label = name
              def self.vs_config = { menu: { name: 'projects', label: 'Projects', icon: 'fa-folder' } }
            end

          See the gem's README for everything else.
        TEXT
      end

      private

      # A file the app already has (perhaps changed): kept, never overwritten
      def keep_or_template(source, path)
        return say_status(:skip, "#{path} (exists: kept as it is)", :yellow) if exist?(path)
        template source, path
      end

      def exist?(path) = File.exist?(File.join(destination_root, path))
      def read(path) = File.read(File.join(destination_root, path))
      def app_name = File.basename(destination_root)
      def gem_root = File.expand_path('../../../..', __dir__)

      def vite_json = (exist?('config/vite.json') ? JSON.parse(read('config/vite.json')) : {})
      def vite_source_dir = vite_json.dig('all', 'sourceCodeDir') || 'app/frontend'
      def entrypoints_dir = vite_json.dig('all', 'entrypointsDir') || 'entrypoints'

      def ensure_vite_installed
        return if exist?('config/vite.json')
        say_status :run, 'bundle exec vite install (vite_rails)', :green
        in_root { run 'bundle exec vite install' }
      end

      # What `vite install` writes: RubyPlugin only.
      def default_vite_config?(content)
        content.include?('vite-plugin-ruby') && !content.include?('resolve') && content.scan(/^\s*\w+\(\),?\s*$/).size <= 1
      end
    end
  end
end
