# The replication status pages (docs/design/replication.md §15): the nodes,
# the conflicts recorded here, the replicated jobs. Read-only scaffolds over
# replication's own tables, for site admins, registered only when replication
# is on (config/replication.yml): an app without it has no such pages.
module VueScaffold::Models::ReplicationStatus
  extend ActiveSupport::Concern

  # Site admins only (not while simulating someone), reading only.
  def self.allowed?(user, permission) = permission.to_s == 'read' && user.is_a?(VueScaffold::User) && user.enabled && user.admin? && user.simulated_user.nil?
  def self.authorized_query(model, user, permission) = allowed?(user, permission) ? model.unscoped : model.none

  def self.read_only = { create: false, update: false, delete: false, mark: false }

  # A page's menu under Replication; the Nodes page also declares Replication
  # itself (one model only: each declaring it set its link to itself, the
  # menu rewritten five times at every boot).
  def self.menu(name, label, icon, order)
    entry = { name: "replication.#{name}", parent: 'replication', i18n: "activerecord.models.replication_#{name.chomp('s')},2", label: label, icon: icon, order: order }
    return [ entry ] unless name == 'nodes'
    [ { name: 'replication', i18n: 'replication.menu', label: 'Replication', icon: 'fa-network-wired', order: 6500 }, entry ]
  end

  # (the class's own methods, defined on it: scaffolding includes the gem's
  # Model module later, whose defaults would otherwise win)
  included do
    def self.authorized_query(user, permission = 'read', options = {}) = VueScaffold::Models::ReplicationStatus.authorized_query(self, user, permission)
    # the same rule for the page as a whole (its menu, list_authorized_for?):
    # without it a model with no authorized_for? counted as open to anyone,
    # its menu shown to visitors (its rows still none)
    def self.authorized_for?(user, permission = 'read', _options = {}) = VueScaffold::Models::ReplicationStatus.allowed?(user, permission)

    # (their own rule, never grants: not Authorizable, whose permissions
    # association would offer grants here and a permissions column)
    scaffold :private if VueScaffold::Replication.enabled?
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
        counts = { alerts: "#{s}.vs_alerts WHERE cleared_at IS NULL", held: "#{s}.vs_held", 'arriving in parts': "#{s}.vs_staging",
                   claims: "#{s}.vs_claims", 'conflicts to report': "#{s}.vs_conflicts WHERE NOT reported" }
                 .transform_values { |from| conn.select_value("SELECT count(*) FROM #{from}").to_i }
        text = "This node: #{me[:state]}#{" (#{me[:reason]})" if me[:reason]}; " + counts.map { |k, v| "#{v} #{k}" }.join(', ')
        style = me[:state] == 'active' && counts[:alerts].zero? ? nil : 'is-danger'
        if (clock = VueScaffold::Replication::Clock.own(conn))
          # (§5.3: over 100 ms a warning here; over 1 s an alert)
          text += "; clock #{clock[:offset].zero? ? 'with' : "#{VueScaffold::Replication::Clock.span(clock[:offset])} #{clock[:offset].positive? ? 'ahead of' : 'behind'}"} the others'"
          style ||= 'is-warning' if clock[:offset].abs >= VueScaffold::Replication::Clock::WARN_MS
        end
        if (routing = VueScaffold::Replication::Routing.state(conn)) && VueScaffold::Replication::Node.peers(conn).any?
          # (replication-routing.md §7: the primary on_primary blocks use, and whether they run here)
          text += "; primary #{routing[:primary] || 'none'}#{' (withdrawing its vote)' if routing[:withdrawing]}, " +
                  (routing[:exclusive] ? 'exclusive' : 'not exclusive: on_primary blocks refused')
          style ||= 'is-warning' unless routing[:exclusive]
        end
        return { style: style, value: text }
      end
      return { style: nil, value: 'Gone' } if record.state == 'gone'
      if record.state == 'witness' # (replication-routing.md §10: only votes)
        vote = VueScaffold::Replication::Routing.votes(conn)[record.origin.to_i]
        return { style: 'is-danger', value: 'Witness: not answering' } unless vote && Time.now - vote[:at] < 60
        return { style: nil, value: "Witness: backs #{vote[:node] || 'no primary'}" }
      end
      peer = VueScaffold::Replication::Status.peers(conn)[record.origin.to_i]
      if peer&.dig(:error)
        since = peer[:error_since] ? I18n.l(peer[:error_since].in_time_zone, format: :short) : '?'
        return { style: 'is-danger', value: "Not answering since #{since}: #{peer[:error]}" }
      end
      head = conn.select_value("SELECT max(seq) FROM #{s}.vs_transactions WHERE origin = #{me[:origin]}").to_i
      acked = conn.select_value("SELECT seq FROM #{s}.vs_peer_positions WHERE peer = #{record.origin.to_i} AND origin = #{me[:origin]}").to_i
      lacking = conn.select_value("SELECT count(*) FROM #{s}.vs_transactions WHERE origin = #{me[:origin]} AND seq > #{acked} AND seq <= #{head}").to_i
      text = lacking.zero? ? 'Up to date' : "Lacks #{lacking} of this node's transactions"
      offset = VueScaffold::Replication::Clock.offsets(conn)[record.origin.to_i]
      text += "; clock #{offset.negative? ? '-' : '+'}#{VueScaffold::Replication::Clock.span(offset)} from this node's" if offset
      if (vote = VueScaffold::Replication::Routing.votes(conn)[record.origin.to_i])
        text += "; backs #{vote[:node] || 'no primary'}#{' (not a candidate: catching up or stopped)' unless vote[:eligible]}"
      end
      { style: lacking.zero? ? nil : 'is-warning', value: text }
    end

    def replication_node_last_contact_column(record, _config)
      me = VueScaffold::Replication::Node.state(ActiveRecord::Base.connection)
      return { style: nil, value: '' } if me.nil? || record.origin == me[:origin]
      at = if record.state == 'witness' then VueScaffold::Replication::Routing.votes(ActiveRecord::Base.connection).dig(record.origin.to_i, :at)
           else VueScaffold::Replication::Status.peers(ActiveRecord::Base.connection).dig(record.origin.to_i, :contacted_at)
           end
      { style: nil, value: at ? I18n.l(at.in_time_zone, format: :short) : 'Never' }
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
        show: { columns: %i[created_at kind tbl record_id detail reported clock_note id] },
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

# Alerts (admin.vs_alerts, §15): those on first, then those cleared (kept 30 days).
module VueScaffold::Models::ReplicationAlert
  extend ActiveSupport::Concern

  included do
    self.table_name = "#{VueScaffold::SCHEMA}.vs_alerts"
    def self.vs_config
      {
        menu: VueScaffold::Models::ReplicationStatus.menu('alerts', 'Alerts', 'fa-bell', 50),
        actions: VueScaffold::Models::ReplicationStatus.read_only,
        list: { columns: %i[on message since notified_at cleared_at] },
        show: { columns: %i[on message key since notified_at cleared_at id] },
        columns: { on: { css_class: 'vs-center', sort_sql: '(cleared_at IS NULL)' } },
        search: { text: %i[message key] },
        sorting: { on: :desc, since: :desc }
      }
    end
    include VueScaffold::Models::ReplicationStatus
  end

  def to_label = message.to_s.truncate(60)

  module ScaffoldColumns
    def replication_alert_on_column(record, _config)
      record.cleared_at ? { style: nil, value: 'Cleared' } : { style: 'is-danger', value: 'On' }
    end
  end
end

# Consistency checks (admin.vs_checks, §15): this node's tables compared with
# its peers', newest first.
module VueScaffold::Models::ReplicationCheck
  extend ActiveSupport::Concern

  included do
    self.table_name = "#{VueScaffold::SCHEMA}.vs_checks"
    def self.vs_config
      {
        menu: VueScaffold::Models::ReplicationStatus.menu('checks', 'Checks', 'fa-check-double', 60),
        actions: VueScaffold::Models::ReplicationStatus.read_only,
        list: { columns: %i[started_at peer state rows mismatches busy] },
        show: { columns: %i[peer state started_at finished_at tables rows mismatches busy differences error id] },
        columns: { differences: { css_class: 'vs-wrap' } },
        search: { text: %i[peer state] },
        sorting: { started_at: :desc }
      }
    end
    include VueScaffold::Models::ReplicationStatus
  end

  def to_label = "#{peer} #{started_at&.strftime('%F %H:%M')}"

  module ScaffoldColumns
    def replication_check_state_column(record, _config)
      style = { 'ok' => nil, 'running' => nil, 'unsettled' => 'is-warning', 'unreachable' => 'is-warning' }.fetch(record.state, 'is-danger')
      { style: style, value: record.state.capitalize }
    end

    # each row that differs: table, id, how (the first 100)
    def replication_check_differences_column(record, _config)
      lines = Array(record.detail).map do |m|
        "#{m['table']} #{m['id']}: #{m['kind'].tr('_', ' ')}#{" (#{m['columns'].join(', ')})" if m['columns'].present?}"
      end
      { style: nil, value: lines.join('; ').presence || '-' }
    end
  end
end
