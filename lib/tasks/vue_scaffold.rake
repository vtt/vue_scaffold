namespace :vue_scaffold do
  namespace :delegation do
    desc 'List enabled permissions that exceed what their parent group holds'
    task check: :environment do
      uncovered = VueScaffold::Delegation.uncovered
      if uncovered.empty?
        puts 'All child group permissions fit within their parent groups.'
      else
        puts "#{uncovered.size} permission(s) exceed their parent group (granted by an admin, or before delegation existed):"
        uncovered.each { |group, label| puts "  #{group}: #{label}" }
      end
    end
  end
end

namespace :vue_scaffold do
  desc 'Create the first admin (LOGIN, EMAIL, NAME, PASSWORD; a random password is printed when none is given), the default language and the declared menus'
  task admin: :environment do
    VueScaffold::Audit.disable do
      code = I18n.default_locale.to_s
      VueScaffold::Language.find_or_create_by!(code: code) { |l| l.name = l.english_name = (code == 'en' ? 'English' : code) }
      login = ENV.fetch('LOGIN', 'admin')
      if (user = VueScaffold::User.find_by(login: login))
        puts "User #{login} exists#{' (admin)' if user.admin?}; nothing changed."
      else
        password = ENV['PASSWORD'].presence || SecureRandom.alphanumeric(16)
        VueScaffold::User.create!(login: login, name: ENV.fetch('NAME', 'Administrator'), email: ENV.fetch('EMAIL', "#{login}@example.com"),
                     password: password, admin: true)
        puts "Created admin #{login}#{" with password: #{password}" unless ENV['PASSWORD'].present?}"
      end
      VueScaffold::Menus.sync!
    end
  end
end

namespace :vue_scaffold do
  namespace :sessions do
    desc 'Delete expired sessions (not written for longer than session_expiry; immutable users\' stay)'
    task cleanup: :environment do
      puts "Deleted #{VueScaffold::Session.delete_expired!} expired sessions"
    end
  end
end

namespace :vue_scaffold do
  namespace :audits do
    desc 'Create the audit trail partitions for this month and the months ahead, remove those past audits_retention_months, and list them'
    task partitions: :environment do
      created = VueScaffold::AuditPartitions.ensure!
      removed = VueScaffold::AuditPartitions.prune!
      key = VueScaffold::AuditPartitions.key
      puts key ? "admin.audits is partitioned on #{key}." : 'admin.audits is not partitioned.'
      puts "Created: #{created.join(', ')}" if created.any?
      puts "Removed (audits_retention_months: #{VueScaffold::AuditPartitions.retention_months}): #{removed.join(', ')}" if removed.any?
      VueScaffold::AuditPartitions.partitions.each { |name| puts "  #{name}" } if key
    end
  end
end

namespace :vue_scaffold do
  # The gem's own __vs_data__ column on audited tables (VueScaffold::Auditable):
  # checked again once tables may have been created or recreated in this
  # process, with the models' cached columns read afresh (the check at boot
  # saw the database as it was before).
  desc 'Add the __vs_data__ column to audited tables that lack it'
  task audit_columns: :environment do
    ActiveRecord::Base.descendants.each { |model| model.reset_column_information unless model.abstract_class? }
    VueScaffold::Auditable.ensure_columns!
  end
end

%w[db:migrate db:schema:load].each do |name|
  Rake::Task[name].enhance { Rake::Task['vue_scaffold:audit_columns'].reenable; Rake::Task['vue_scaffold:audit_columns'].invoke } if Rake::Task.task_defined?(name)
end
Rake::Task['db:seed'].enhance([ 'vue_scaffold:audit_columns' ]) if Rake::Task.task_defined?('db:seed')

namespace :vue_scaffold do
  namespace :files do
    desc 'Remove files from the download cache written more than attachment_cache_days ago (DAYS= for another age)'
    task prune: :environment do
      days = ENV['DAYS'].presence&.to_f || VueScaffold.config.attachment_cache_days
      puts "Removed #{VueScaffold::Attachments.prune_cache!(days)} cached files (older than #{days} days) from #{VueScaffold::Attachments.cache_dir || 'no cache'}"
    end
  end
end

# Replication (docs/design/replication.md): config/replication.yml turns it on.
namespace :vue_scaffold do
  namespace :replication do
    settings = -> { VueScaffold::Replication.settings or abort 'config/replication.yml: no section for this environment (replication is off)' }

    desc "Prepare this node's database: the gem's replication tables and functions, the replicated tables' triggers, the peer role (or the SQL to create it)"
    task setup: :environment do
      s = settings.call
      conn = ActiveRecord::Base.connection
      begin
        VueScaffold::Replication::Schema.create_role!(conn, password: s.password)
      rescue ActiveRecord::StatementInvalid => e
        puts "Couldn't create the #{VueScaffold::Replication::Schema::PEER_ROLE} role (#{e.message.lines.first.strip}); an administrator runs:"
        puts VueScaffold::Replication::Schema.role_sql(conn, '<the replication password>')
      end
      VueScaffold::Replication.prepare!(conn)
      puts "Prepared: #{VueScaffold::Replication::Attach.candidates(conn, local: s.local_tables).size} replicated table(s)."
    end

    desc 'Re-attach the replicated tables (after migrations: new tables, columns, foreign keys)'
    task attach: :environment do
      settings.call
      VueScaffold::Replication.prepare!
    end

    desc 'Make this database the first node of a new cluster'
    task init: :environment do
      s = settings.call
      conn = ActiveRecord::Base.connection
      VueScaffold::Replication.prepare!(conn)
      state = VueScaffold::Replication::Node.init!(conn, node: s.node, conninfo: VueScaffold::Replication::Settings.address_conninfo(s.address, conn.current_database))
      puts "#{state[:node]}: the first node (origin #{state[:origin]}, epoch #{state[:epoch]})."
    end

    desc "Turn this database, a copy of a live node's (younger than keep), into this node; through the first seed"
    task join: :environment do
      s = settings.call
      conn = ActiveRecord::Base.connection
      seed_address = s.seeds.first or abort 'replication.yml: no seeds'
      seed = VueScaffold::Replication::Sql.connect("#{VueScaffold::Replication::Settings.address_conninfo(seed_address, conn.current_database)} #{s.peer_credentials}")
      VueScaffold::Replication.prepare!(conn)
      state = VueScaffold::Replication::Node.join!(conn, node: s.node, seed: seed, conninfo: VueScaffold::Replication::Settings.address_conninfo(s.address, conn.current_database))
      puts "#{state[:node]}: joined (origin #{state[:origin]})."
    ensure
      seed&.close
    end

    desc "Run this node's replicator (in the foreground; one per node)"
    task run: :environment do
      s = settings.call
      replicator = VueScaffold::Replication::Replicator.new(VueScaffold::Replication.local_conninfo, logger: Logger.new($stdout), peer_credentials: s.peer_credentials)
      %w[INT TERM].each { |signal| trap(signal) { replicator.stop } }
      replicator.run
    end

    desc "This node's replication state: peers, positions, held changes, conflicts"
    task status: :environment do
      conn = ActiveRecord::Base.connection
      state = VueScaffold::Replication::Node.state(conn) or abort 'Not a node (run vue_scaffold:replication:init or join).'
      puts "#{state[:node]} (origin #{state[:origin]}): #{state[:state]}#{" (#{state[:reason]})" if state[:reason]}"
      head = conn.select_value("SELECT max(seq) FROM #{VueScaffold::SCHEMA}.vs_transactions WHERE origin = #{state[:origin]}").to_i
      conn.select_rows("SELECT origin, node, conninfo, state FROM #{VueScaffold::SCHEMA}.vs_nodes WHERE origin <> #{state[:origin]} ORDER BY origin").each do |origin, node, info, st|
        acked = conn.select_value("SELECT seq FROM #{VueScaffold::SCHEMA}.vs_peer_positions WHERE peer = #{origin} AND origin = #{state[:origin]}").to_i
        puts "  #{node} (origin #{origin}, #{st}) #{info}: has #{acked} of our #{head} transaction(s)"
      end
      puts "  positions here: #{conn.select_value("SELECT #{VueScaffold::SCHEMA}.vs_positions_json()")}"
      puts "  held changes: #{conn.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_held")}, conflicts: #{conn.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_conflicts")}"
    end
  end
end

namespace :vue_scaffold do
  namespace :replication do
    # Migrations run with capture off: each node runs its own (§13).
    task capture_off: :environment do
      ActiveRecord::Base.connection.execute("SET vs.capture = 'off'") if VueScaffold::Replication.enabled?
    end
  end
end

# Migrations run with capture off; afterwards new tables, columns and foreign
# keys get their triggers.
if Rake::Task.task_defined?('db:migrate')
  Rake::Task['db:migrate'].enhance([ 'vue_scaffold:replication:capture_off' ]) do
    Rake::Task['vue_scaffold:replication:attach'].invoke if VueScaffold::Replication.enabled?
  end
end
