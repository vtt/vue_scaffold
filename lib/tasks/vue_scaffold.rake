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
