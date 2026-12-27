namespace :vue_scaffold do
  namespace :alerts do
    desc "Run the app alerts' round now (checks due, expired events, emails): what the replicator, or VueScaffold::AlertsJob without replication, does every minute"
    task check: :environment do
      abort 'App alerts are off: config.alerts declares no check, kind or recipients.' unless VueScaffold.config.alerts.configured?
      VueScaffold::Alerts.round! or abort 'Not run: the alert tables are missing, or a round is already running on this node.'
      open = VueScaffold::Alert.unscoped.open.order(:opened_at).to_a
      puts open.empty? ? 'No alerts on.' : open.map { |alert| "#{alert.level}#{" (#{alert.node})" if alert.node}: #{alert.message}" }
    end
  end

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
  desc 'Create the first admin (LOGIN, EMAIL, NAME, PASSWORD; a random password is printed when none is given), the default language, the declared menus and the help pages'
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
      VueScaffold::Helps.sync!
    end
  end

  desc "Load the help pages (the gem's config/helps, then the app's): missing ones created, unedited ones brought up to date, edited ones kept (FORCE=1: replaced too)"
  task helps: :environment do
    result = VueScaffold::Helps.sync!(force: ENV['FORCE'].present?)
    result.each { |what, names| puts "#{what}: #{names.size}#{" (#{names.join(', ')})" if names.any? && names.size <= 40}" }
    puts 'kept: edited since loaded; FORCE=1 replaces them with the files' if result[:kept].any?
  end
end

namespace :vue_scaffold do
  namespace :jobs do
    # skiplock schedules the CRON jobs when its master worker starts (in the
    # app's process), and a failure there only shows in its log: a node
    # whose app started before it could write (a copy not joined yet) has
    # none until its next start. Run after a join (replication:nodes:join).
    desc "Check the job queue's CRON schedules (skiplock): every job class with a CRON has its row; missing ones scheduled, else an error"
    task schedules: :environment do
      next puts('vue_scaffold:jobs:schedules: no skiplock here') unless defined?(Skiplock::Cron) && defined?(Skiplock::Job)
      Rails.application.eager_load!
      wanted = ActiveJob::Base.descendants.select { |job| job.name && job.const_defined?('CRON') }.map(&:name).sort
      have = -> { Skiplock::Job.where.not(cron: nil).distinct.pluck(:job_class) }
      missing = wanted - have.call
      next puts("CRON jobs: all #{wanted.size} scheduled") if missing.empty?
      puts "CRON jobs not scheduled: #{missing.join(', ')}; scheduling them"
      Skiplock::Cron.setup
      still = wanted - have.call
      abort "CRON jobs still not scheduled: #{still.join(', ')} (skiplock's log says why)" if still.any?
      puts "CRON jobs: #{missing.size} scheduled now, all #{wanted.size} in place"
    end
  end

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
        puts "Couldn't create the #{VueScaffold::Replication::Schema.peer_role} role (#{e.message.lines.first.strip}); an administrator runs:"
        puts VueScaffold::Replication::Schema.role_sql(conn, '<the replication password>')
      end
      VueScaffold::Replication.prepare!(conn)
      puts "Prepared: #{VueScaffold::Replication::Attach.candidates(conn, local: VueScaffold::Replication::Declarations.lists[:local]).size} replicated table(s)."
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

    # WAIT (default 15m; 90s, 15m, 2h or seconds): how long join keeps trying
    # while a node can't be reached or the nodes don't agree on membership yet
    # (restarting, a previous join still on its way)
    wait_seconds = lambda do
      text = ENV['WAIT'].presence || '15m'
      number = text[/\A\d+/] or abort "WAIT=#{text}: a duration such as 90s, 15m or 2h"
      number.to_i * { 's' => 1, '' => 1, 'm' => 60, 'h' => 3600 }.fetch(text[/[a-z]*\z/]) { abort "WAIT=#{text}: a duration such as 90s, 15m or 2h" }
    end

    join = lambda do |name|
      s = settings.call
      conn = ActiveRecord::Base.connection
      seed_address = s.seeds.first or abort 'replication.yml: no seeds'
      wait = wait_seconds.call
      give_up = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
      say = ->(why) { puts "#{Time.now.strftime('%H:%M:%S')} waiting (up to #{ENV['WAIT'].presence || '15m'} in all): #{why}" }
      begin
        seed = VueScaffold::Replication::Sql.connect("#{VueScaffold::Replication::Settings.address_conninfo(seed_address, conn.current_database)} #{s.peer_credentials}")
      rescue PG::ConnectionBad => e
        raise if Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10 > give_up
        say.call("the seed (#{seed_address}) can't be reached: #{e.message.lines.first.to_s.strip}")
        sleep 10
        retry
      end
      VueScaffold::Replication.prepare!(conn)
      state = VueScaffold::Replication::Node.join!(conn, node: name || s.node, seed: seed, keep_seconds: s.keep_seconds,
                                                   conninfo: VueScaffold::Replication::Settings.address_conninfo(s.address, conn.current_database),
                                                   wait: [ give_up - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0 ].max, on_wait: say)
      puts "#{state[:node]}: joined (origin #{state[:origin]})."
      cleared = state[:cleared_jobs].to_h.select { |_, n| n.positive? }
      puts "The job queue copied from the seed's database emptied (#{cleared.map { |t, n| "#{t}: #{n}" }.join(', ')}): its jobs are the seed's to run." if cleared.any?
    rescue ArgumentError, VueScaffold::Replication::Refused, PG::ConnectionBad => e
      abort "#{name || s&.node}: not joined: #{e.message}"
    ensure
      seed&.close
    end

    desc "Turn this database, a copy of a live node's (younger than keep), into this node, through the first seed (WAIT=15m: how long to wait for every node to be up and agree)"
    task(join: :environment) { join.call(nil) }

    desc "This node's database was lost: turn a fresh copy of a live node's into this node again (a new origin; what only the lost database had is gone; WAIT as for join)"
    task(rejoin: :environment) { join.call(nil) }

    desc 'This database was moved intact (dumped and restored with the app stopped, or upgraded): let it take writes again'
    task confirm: :environment do
      state = VueScaffold::Replication::Node.confirm!(ActiveRecord::Base.connection)
      puts "#{state[:node]}: #{state[:state]}."
    end

    desc 'Every node was lost and this database is restored from a backup: start a new epoch with this node alone (the others are copied from it and rejoin)'
    task reset: :environment do
      abort 'Set CONFIRM=yes: every other node will have to be copied from this one and rejoin.' unless ENV['CONFIRM'] == 'yes'
      state = VueScaffold::Replication::Node.reset!(ActiveRecord::Base.connection)
      puts "#{state[:node]}: a new epoch (#{state[:epoch]}), alone."
    end

    desc "Take replication out of this database for good (CONFIRM=yes): triggers, version columns, replication's own tables; the data stays. Remove the node from the others first (remove)"
    task uninstall: :environment do
      abort 'Set CONFIRM=yes: this database stops replicating for good (rejoining means a fresh copy).' unless ENV['CONFIRM'] == 'yes'
      VueScaffold::Replication.uninstall!(ActiveRecord::Base.connection)
      puts "Replication removed from this database (the #{VueScaffold::Replication::Schema.peer_role} role stays; config/replication.yml: remove it too)."
    end

    desc 'Remove a node for good (NAME=...): gone on every node, its calls refused. DRAIN=1: first wait (WAIT seconds, 900) until every node holds all it wrote (stop its writes first)'
    task remove: :environment do
      name = ENV['NAME'].presence or abort 'NAME=<node>'
      if ENV['DRAIN'].present? # (writes on it stopped first: every node to hold all it wrote, §12.6)
        settings.call
        begin
          VueScaffold::Replication::Node.drain!(ActiveRecord::Base.connection, name, wait: ENV['WAIT'].presence&.to_i || 900,
                                                on_wait: ->(why) { puts "#{why}; waiting" })
        rescue VueScaffold::Replication::Refused => e
          abort "Not removed: #{e.message}"
        end
      end
      VueScaffold::Replication::Node.remove!(ActiveRecord::Base.connection, name)
      puts "#{name}: removed."
    end

    desc 'Add a witness (replication-routing.md §10): NAME=w1 ADDRESS=10.77.0.9[:port][/database] [ADMIN=conninfo allowed to create the schema and role; default: this app\'s database user]'
    task witness: :environment do
      s = settings.call
      name = ENV['NAME'].presence or abort 'NAME=<witness name>'
      address = ENV['ADDRESS'].presence or abort 'ADDRESS=<host[:port][/database] on the mesh>'
      conn = ActiveRecord::Base.connection
      state = VueScaffold::Replication::Node.state(conn) or abort 'Not a node (run vue_scaffold:replication:init or join first).'
      db = ActiveRecord::Base.connection_db_config.configuration_hash
      conninfo = VueScaffold::Replication::Settings.address_conninfo(address, db[:database])
      admin = ENV['ADMIN'].presence || [ conninfo, ("user=#{db[:username]}" if db[:username]), ("password=#{db[:password]}" if db[:password]) ].compact.join(' ')
      witness = VueScaffold::Replication::Sql.connect(admin.include?('host=') ? admin : "#{conninfo} #{admin}")
      begin
        VueScaffold::Replication::Witness.install!(witness, epoch: state[:epoch], password: s.password)
      ensure
        witness.close
      end
      VueScaffold::Replication::Witness.register!(conn, node: name, conninfo: conninfo)
      puts "#{name}: a witness at #{conninfo} (it replicates to the other nodes with membership; remove it with vue_scaffold:replication:remove NAME=#{name})."
    end

    desc "Compare this node's replicated tables and their settings with its peers' (PEER=name: only that one; TABLES=a,b: only those), every peer, not only those after this node"
    task check: :environment do
      settings.call
      conn = VueScaffold::Replication::Sql.connect(VueScaffold::Replication.local_conninfo)
      peers = VueScaffold::Replication::Node.peers(conn).select { |_, node, info| info && (ENV['PEER'].blank? || node == ENV['PEER']) }
      abort "No such active peer: #{ENV['PEER']}" if peers.empty? && ENV['PEER'].present?
      settings.call
      ids = VueScaffold::Replication::Consistency.check!(conn, peers: peers, tables: ENV['TABLES']&.split(','), logger: Logger.new($stdout))
      differ = false
      conn.select_rows("SELECT peer, state, tables, rows, mismatches, busy, detail, error, settings FROM #{VueScaffold::SCHEMA}.vs_checks WHERE id IN (#{ids.map { |i| conn.quote(i) }.join(', ').presence || 'NULL'})").each do |peer, state, tables, rows, mismatches, busy, detail, error, differences|
        puts "#{peer}: #{state}#{": #{error}" if error} (#{rows} rows in #{tables} tables, #{mismatches} mismatch(es), #{busy} busy)"
        JSON.parse(detail).each { |m| puts "  #{m['table']} #{m['id']}: #{m['kind']}#{" (#{m['columns'].join(', ')})" if m['columns'].any?}" }
        differences = JSON.parse(differences.to_s.presence || '[]')
        puts "  settings that differ from #{peer}'s:", *differences.map { |d| "    #{VueScaffold::Replication::Consistency.describe_setting(d)}" } if differences.any?
        differ ||= differences.any?
      end
      abort if differ || conn.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_checks WHERE id IN (#{ids.map { |i| conn.quote(i) }.join(', ').presence || 'NULL'}) AND state <> 'ok'").to_i.positive?
    ensure
      conn&.close
    end

    desc 'Delete from the log what every node has and is older than keep (the replicator does it every 10 minutes)'
    task prune: :environment do
      puts "#{VueScaffold::Replication::Node.prune!(ActiveRecord::Base.connection, keep_seconds: settings.call.keep_seconds)} transaction(s) pruned."
    end

    desc "Run this node's replicator (in the foreground; one per node)"
    task run: :environment do
      s = settings.call
      logger = Logger.new($stdout)
      (warning = VueScaffold::Replication::Alerts.unemailed_warning(s)) && logger.warn(warning)
      replicator = VueScaffold::Replication::Replicator.new(VueScaffold::Replication.local_conninfo, logger: logger,
                                                            peer_credentials: s.peer_credentials, keep_seconds: s.keep_seconds, routing: s.primary,
                                                            on_applied: lambda {
                                                              ActiveRecord::Base.connection_pool.with_connection do
                                                                VueScaffold::Replication::Hooks.run!
                                                                VueScaffold::Replication::Jobs.tick! # replicated jobs (§14)
                                                                VueScaffold::Replication::Alerts.check! # (§15)
                                                                VueScaffold::Alerts.round_safely!(logger) # the app's own alerts (app-alerts.md): apart, never stopping replication's work
                                                                VueScaffold::Replication::Consistency.run_if_due!(VueScaffold::Replication.local_conninfo, logger: logger) # (§15, its own thread)
                                                              end
                                                            })
      %w[INT TERM].each { |signal| trap(signal) { replicator.stop } }
      replicator.run
    end

    desc "This node's replication state: peers, positions, held changes, conflicts"
    task status: :environment do
      conn = ActiveRecord::Base.connection
      state = VueScaffold::Replication::Node.state(conn) or abort 'Not a node (run vue_scaffold:replication:init or join).'
      puts "#{state[:node]} (origin #{state[:origin]}): #{state[:state]}#{" (#{state[:reason]})" if state[:reason]}"
      (warning = VueScaffold::Replication::Alerts.unemailed_warning) && puts("Warning: #{warning}")
      head = conn.select_value("SELECT max(seq) FROM #{VueScaffold::SCHEMA}.vs_transactions WHERE origin = #{state[:origin]}").to_i
      conn.select_rows("SELECT origin, node, conninfo, state FROM #{VueScaffold::SCHEMA}.vs_nodes WHERE origin <> #{state[:origin]} ORDER BY origin").each do |origin, node, info, st|
        acked = conn.select_value("SELECT seq FROM #{VueScaffold::SCHEMA}.vs_peer_positions WHERE peer = #{origin} AND origin = #{state[:origin]}").to_i
        offset = VueScaffold::Replication::Clock.offsets(conn)[origin.to_i]
        clock = offset ? ", clock #{offset.negative? ? '-' : '+'}#{VueScaffold::Replication::Clock.span(offset)}" : ''
        puts "  #{node} (origin #{origin}, #{st}) #{info}: has #{acked} of our #{head} transaction(s)#{clock}"
      end
      if (own = VueScaffold::Replication::Clock.own(conn))
        puts "  clock: #{VueScaffold::Replication::Clock.span(own[:offset])} #{own[:offset].negative? ? 'behind' : 'ahead of'} the others' (#{own[:nodes]} nodes)"
      end
      puts "  positions here: #{conn.select_value("SELECT #{VueScaffold::SCHEMA}.vs_positions_json()")}"
      puts "  held changes: #{conn.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_held")}, conflicts: #{conn.select_value("SELECT count(*) FROM #{VueScaffold::SCHEMA}.vs_conflicts")}"
      # (replication-routing.md §4.1: the app's own role at the primary's mesh address)
      if (routing = VueScaffold::Replication::Routing.state(conn)) && routing[:primary] && routing[:primary] != state[:node]
        node, error = VueScaffold::Replication::Primary.unreachable_primary
        puts(node ? "  on_primary: #{node}'s database refused: #{error}" : "  on_primary: #{routing[:primary]}'s database reached")
      end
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
