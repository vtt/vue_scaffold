# The role the replication peers log in as, for the Capistrano tasks
# (mesh.cap's pg_hba.conf line, nodes.cap's role for a copy's grants): the
# app's config.replication_role, read from its initializers (Capistrano
# doesn't boot Rails), else the gem's default, vs_peer. Apps sharing a
# PostgreSQL server each have their own (docs/design/replication.md §3.2),
# so a fixed vs_peer would let one app's peers into another's line.
#
# Only a plain string is read (config.replication_role = 'shop_peer'): one set
# from ENV, a constant or a method can't be known here, and guessing vs_peer
# would add the wrong line; the task stops and asks for
# set :vs_replication_role, '...' in deploy.rb instead.
module VueScaffold
  module CapistranoReplicationRole
    DEFAULT = 'vs_peer'
    NAME = /\A[a-z_][a-z0-9_]{0,62}\z/ # (as VueScaffold::Config::ROLE_NAME)
    ASSIGNED = /\breplication_role\s*=\s*(?:(['"])([^'"]*)\1|(\S.*))/

    class Unknown < StandardError; end

    module_function

    # the role the app's initializers set (root: the app's directory)
    def from_app(root)
      found = Dir[File.join(root, 'config', 'initializers', '**', '*.rb')].sort.filter_map do |path|
        File.foreach(path).filter_map do |line|
          next if line.lstrip.start_with?('#')
          match = line.match(ASSIGNED) or next
          raise Unknown, "#{path}: config.replication_role isn't a plain string (#{match[3].strip}): set :vs_replication_role, '<the role>' in deploy.rb" unless match[2]
          match[2]
        end.first
      end
      raise Unknown, "config.replication_role is set differently in two initializers (#{found.uniq.join(', ')}): set :vs_replication_role in deploy.rb" if found.uniq.size > 1
      check!(found.first || DEFAULT)
    end

    # a plain PostgreSQL identifier: it goes into SQL and pg_hba.conf as it is
    def check!(role)
      raise Unknown, "the replication role #{role.inspect} isn't a plain PostgreSQL identifier (lowercase letters, digits, _; 63 at most)" unless role.to_s.match?(NAME)
      role.to_s
    end
  end
end
