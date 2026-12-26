module VueScaffold
  # Concerns for the admin platform's models; the host app keeps the classes
  # (their names are stored in polymorphic type columns) and includes these.
  module Models
    autoload :User, 'vue_scaffold/models/user'
    autoload :Identity, 'vue_scaffold/models/identity'
    autoload :TrustedDevice, 'vue_scaffold/models/trusted_device'
    autoload :Passkey, 'vue_scaffold/models/passkey'
    autoload :Membership, 'vue_scaffold/models/membership'
    autoload :Group, 'vue_scaffold/models/group'
    autoload :Permission, 'vue_scaffold/models/permission'
    autoload :Comment, 'vue_scaffold/models/comment'
    autoload :Audit, 'vue_scaffold/models/audit'
    autoload :Session, 'vue_scaffold/models/session'
    autoload :Menu, 'vue_scaffold/models/menu'
    autoload :Help, 'vue_scaffold/models/help'
    autoload :HelpTranslation, 'vue_scaffold/models/help_translation'
    autoload :Configuration, 'vue_scaffold/models/configuration'
    autoload :Language, 'vue_scaffold/models/language'
    autoload :Translation, 'vue_scaffold/models/translation'
    autoload :Alert, 'vue_scaffold/models/alert'
    autoload :AlertEvent, 'vue_scaffold/models/alert'
    # replication's status pages (registered only when replication is on)
    autoload :ReplicationStatus, 'vue_scaffold/models/replication_status'
    autoload :ReplicationNode, 'vue_scaffold/models/replication_status'
    autoload :ReplicationConflict, 'vue_scaffold/models/replication_status'
    autoload :ReplicationJob, 'vue_scaffold/models/replication_status'
    autoload :ReplicationAlert, 'vue_scaffold/models/replication_status'
    autoload :ReplicationCheck, 'vue_scaffold/models/replication_status'
  end
end
