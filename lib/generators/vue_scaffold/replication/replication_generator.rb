require 'rails/generators'

module VueScaffold
  module Generators
    # Sets an app up for replication across servers (docs/design/replication.md):
    #
    #   bin/rails generate vue_scaffold:replication
    #
    # config/replication.yml.example, the tests' check of the writes a cluster
    # would refuse (test/test_helper.rb), the Capistrano tasks in the Capfile
    # (require 'vue_scaffold/capistrano'), and what's left for the app's own
    # deploy code: the stage's node properties, the linked file, migrations on
    # every node, the replicator's systemd unit.
    class ReplicationGenerator < Rails::Generators::Base
      source_root File.expand_path('templates', __dir__)

      desc "Set the app up for replication: config/replication.yml.example, vue_scaffold's Capistrano tasks, and the deploy settings to add."

      def example
        template 'replication.yml.example.tt', 'config/replication.yml.example'
      end

      def ignore_the_real_one
        return unless File.exist?(File.join(destination_root, '.gitignore'))
        return if File.read(File.join(destination_root, '.gitignore')).match?(%r{^/?config/replication\.yml$})
        append_to_file '.gitignore', "\n# each server its own (from config/replication.yml.example)\n/config/replication.yml\n"
      end

      # the tests find the writes a cluster would refuse (Replication::WriteCheck)
      def write_check
        path = File.join(destination_root, 'test/test_helper.rb')
        unless File.exist?(path)
          say_status :skip, 'no test/test_helper.rb: call VueScaffold::Replication::WriteCheck.enable! once the test database is loaded', :yellow
          return
        end
        return if File.read(path).include?('WriteCheck.enable!')
        append_to_file 'test/test_helper.rb', <<~RUBY

          # replication: a write a cluster would refuse (a unique value set without a claim: insert_all,
          # upsert_all, update_all, update_columns, raw SQL) fails its test (vue_scaffold's Replication::WriteCheck)
          VueScaffold::Replication::WriteCheck.enable!
        RUBY
      end

      def capfile
        path = File.join(destination_root, 'Capfile')
        unless File.exist?(path)
          say_status :skip, 'no Capfile (Capistrano not set up): add require "vue_scaffold/capistrano" to it later', :yellow
          return
        end
        return if File.read(path).include?('vue_scaffold/capistrano')
        line = %(require "vue_scaffold/capistrano" # replication: the WireGuard mesh, chrony, PostgreSQL, the replicator around deploys\n)
        if File.read(path).match?(%r{^require ["']capistrano/deploy["']\s*$})
          inject_into_file 'Capfile', line, after: %r{^require ["']capistrano/deploy["']\s*\n}
        else
          append_to_file 'Capfile', line
        end
      end

      def next_steps
        say <<~TEXT

          Left for your deploy code:

          config/deploy/<stage>.rb, each node (nat: true behind NAT; relay:, endpoint:, ntp: as needed; PostgreSQL
          on a server behind the node: db: { host: '192.168.10.5', ssh: 'deploy@192.168.10.5' }):
            server 'node1.example.org', user: 'deploy', roles: %w[app db web], vs_node: 'node1', mesh: '10.77.0.1'
            server 'node2.example.org', user: 'deploy', roles: %w[app db web], vs_node: 'node2', mesh: '10.77.0.2'

          config/deploy.rb:
            append :linked_files, 'config/replication.yml'                  # each server's own
            set :migration_servers, -> { release_roles(fetch(:migration_role)) }   # every node migrates its own database

          The replicator's service on each server (#{'vs-replicate-<stage>'}, Capistrano stops and starts it
          around deploys), a systemd unit such as:
            [Unit]
            Description=vue_scaffold replicator
            After=network.target postgresql.service wg-quick@wg0.service
            [Service]
            WorkingDirectory=<deploy_to>/current
            Environment=RAILS_ENV=<stage>
            ExecStart=<bundle> exec rails vue_scaffold:replication:run
            User=<deploy user>
            Restart=on-failure
            RestartSec=5
            [Install]
            WantedBy=multi-user.target
          and a sudo rule for the deploy user, its exact commands (sudo-rs refuses wildcards):
            <deploy user> ALL=(root) NOPASSWD: /usr/sbin/service vs-replicate-<stage> start, /usr/sbin/service vs-replicate-<stage> stop, /usr/sbin/service vs-replicate-<stage> restart

          Then: cap <stage> replication:mesh:plan, replication:mesh, replication:chrony, replication:pgsql
          (root commands: sudo asks the deploy user's password once per run, or VS_SUDO_PASSWORD).
        TEXT
      end
    end
  end
end
