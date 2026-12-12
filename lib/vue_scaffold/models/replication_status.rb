# The replication status pages (docs/design/replication.md §15): the nodes,
# the conflicts recorded here, the replicated jobs. Read-only scaffolds over
# replication's own tables, for site admins, registered only when replication
# is on (config/replication.yml): an app without it has no such pages.
module VueScaffold::Models::ReplicationStatus
  extend ActiveSupport::Concern

  # Site admins only (not while simulating someone), reading only.
  def self.authorized_query(model, user, permission)
    return model.none unless permission.to_s == 'read' && user.is_a?(VueScaffold::User) && user.enabled && user.admin? && user.simulated_user.nil?
    model.unscoped
  end

  def self.read_only = { create: false, update: false, delete: false, mark: false }

  def self.menu(name, label, icon, order) = [
    { name: 'replication', i18n: 'replication.menu', label: 'Replication', icon: 'fa-network-wired', order: 7500 },
    { name: "replication.#{name}", parent: 'replication', i18n: "activerecord.models.replication_#{name.chomp('s')},2", label: label, icon: icon, order: order }
  ]

  # (the class's own methods, defined on it: scaffolding includes the gem's
  # Model module later, whose defaults would otherwise win)
  included do
    def self.authorized_query(user, permission = 'read', options = {}) = VueScaffold::Models::ReplicationStatus.authorized_query(self, user, permission)

    if VueScaffold::Replication.enabled?
      include VueScaffold::Authorizable
      scaffold :private
    end
  end
end

# The nodes (admin.vs_nodes): each node's state, address and how it stands
# with this one.
module VueScaffold::Models::ReplicationNode
  extend ActiveSupport::Concern

  included do
    self.table_name = "#{VueScaffold::SCHEMA}.vs_nodes"
    def self.vs_config
      {
        menu: VueScaffold::Models::ReplicationStatus.menu('nodes', 'Nodes', 'fa-server', 100),
        actions: VueScaffold::Models::ReplicationStatus.read_only,
        list: { columns: %i[node origin state standing last_contact address] },
        show: { columns: %i[node origin state standing last_contact address created_at id] },
        columns: { origin: { css_class: 'vs-center' }, state: { css_class: 'vs-center' } },
        search: { text: %i[node] },
        sorting: { origin: :asc }
      }
    end
    include VueScaffold::Models::ReplicationStatus
  end

  def to_label = node

  # this node's state: [origin, state, reason, epoch]
  def self.here = VueScaffold::Replication::Node.state(ActiveRecord::Base.connection)

  # List/show columns (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def replication_node_standing_column(record, _config)
      conn = ActiveRecord::Base.connection
      me = VueScaffold::Replication::Node.state(conn) or return { style: nil, value: '' }
      s = VueScaffold::SCHEMA
      if record.origin == me[:origin]
        counts = { held: "#{s}.vs_held", 'arriving in parts': "#{s}.vs_staging", claims: "#{s}.vs_claims", 'conflicts to report': "#{s}.vs_conflicts WHERE NOT reported" }
                 .transform_values { |from| conn.select_value("SELECT count(*) FROM #{from}").to_i }
        text = "This node: #{me[:state]}#{" (#{me[:reason]})" if me[:reason]}; " + counts.map { |k, v| "#{v} #{k}" }.join(', ')
        return { style: me[:state] == 'active' ? nil : 'is-danger', value: text }
      end
      return { style: nil, value: 'Gone' } if record.state == 'gone'
      head = conn.select_value("SELECT max(seq) FROM #{s}.vs_transactions WHERE origin = #{me[:origin]}").to_i
      acked = conn.select_value("SELECT seq FROM #{s}.vs_peer_positions WHERE peer = #{record.origin.to_i} AND origin = #{me[:origin]}").to_i
      lacking = conn.select_value("SELECT count(*) FROM #{s}.vs_transactions WHERE origin = #{me[:origin]} AND seq > #{acked} AND seq <= #{head}").to_i
      { style: lacking.zero? ? nil : 'is-warning', value: lacking.zero? ? 'Up to date' : "Lacks #{lacking} of this node's transactions" }
    end

    def replication_node_last_contact_column(record, _config)
      me = VueScaffold::Replication::Node.state(ActiveRecord::Base.connection)
      return { style: nil, value: '' } if me.nil? || record.origin == me[:origin]
      at = ActiveRecord::Base.connection.select_value("SELECT max(updated_at) FROM #{VueScaffold::SCHEMA}.vs_peer_positions WHERE peer = #{record.origin.to_i}")
      { style: nil, value: at ? I18n.l(Time.zone.parse(at.to_s), format: :short) : 'Never' }
    end

    def replication_node_address_column(record, _config)
      { style: nil, value: record.conninfo.to_s.split.grep(/\A(host|port|dbname)=/).join(' ') } # (never a password)
    end
  end
end

# The conflicts recorded on this node (admin.vs_conflicts, §9.7): this node's
# writes that lost, newest first.
module VueScaffold::Models::ReplicationConflict
  extend ActiveSupport::Concern

  included do
    self.table_name = "#{VueScaffold::SCHEMA}.vs_conflicts"
    def self.vs_config
      {
        menu: VueScaffold::Models::ReplicationStatus.menu('conflicts', 'Conflicts', 'fa-code-branch', 200),
        actions: VueScaffold::Models::ReplicationStatus.read_only,
        list: { columns: %i[created_at kind tbl record_id reported] },
        show: { columns: %i[created_at kind tbl record_id detail reported id] },
        search: { text: %i[kind tbl] },
        sorting: { created_at: :desc }
      }
    end
    include VueScaffold::Models::ReplicationStatus
  end

  def to_label = "#{kind} #{tbl}"
end

# The replicated jobs (admin.vs_jobs, §14): where they run and how they went.
module VueScaffold::Models::ReplicationJob
  extend ActiveSupport::Concern

  included do
    self.table_name = "#{VueScaffold::SCHEMA}.vs_jobs"
    def self.vs_config
      {
        menu: VueScaffold::Models::ReplicationStatus.menu('jobs', 'Jobs', 'fa-tasks', 300),
        actions: VueScaffold::Models::ReplicationStatus.read_only,
        list: { columns: %i[created_at job_class kind state node attempts finished_at] },
        show: { columns: %i[created_at job_class kind owner state node scheduled_at started_at finished_at attempts error id] },
        columns: { state: { css_class: 'vs-center' }, attempts: { css_class: 'vs-center' } },
        search: { text: %i[job_class state node error] },
        sorting: { created_at: :desc }
      }
    end
    include VueScaffold::Models::ReplicationStatus
  end

  def to_label = job_class
end
