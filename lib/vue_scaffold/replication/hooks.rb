# What the app sees of changes applied from other nodes (§9.8), and conflicts
# turned into audit entries (§9.7). Run by the node's replicator process (the
# app loaded), after each apply and every 30 s:
#
# - applied changes: the changed records are signalled to open pages (as a
#   local write would, VueScaffold::Live; not with the replication alone) and
#   a model's own hook runs:
#
#     class Invoice < ApplicationRecord
#       # changes: { created: [ids], updated: [ids], deleted: [ids] }
#       def self.vs_on_replicated(changes) = ...
#     end
#
#   Hooks run once per node, at least once (a crash may run one again), so they
#   must tolerate repeats; they write only node-local data (a replicated write
#   from a hook would be made once per node): such a write is refused (VS004).
# - conflicts recorded here (this node's write lost, §9.7): an audit entry on
#   the record, an ordinary write, so it reaches every node once. With the
#   replication alone (no audit trail, users or recycle bin) they stay in
#   vs_conflicts (rake vue_scaffold:replication:status counts them).
module VueScaffold
  module Replication
    module Hooks
      module_function

      BATCH = 500
      ACTIONS = { 'I' => :created, 'U' => :updated, 'D' => :deleted }.freeze

      # Runs hooks for what was applied since the last run; returns the
      # number of transactions handled.
      def run!(conn = ActiveRecord::Base.connection)
        me = Node.state(conn) or return 0
        handled = 0
        conn.select_rows("SELECT origin, seq FROM #{SCHEMA}.vs_positions WHERE origin <> #{me[:origin]}").each do |origin, applied|
          from = conn.select_value("SELECT seq FROM #{SCHEMA}.vs_hook_positions WHERE origin = #{origin}")
          unless from
            # the first run: from now on (what came with a copy, or before, isn't news)
            conn.execute("INSERT INTO #{SCHEMA}.vs_hook_positions (origin, seq) VALUES (#{origin}, #{applied}) ON CONFLICT DO NOTHING")
            next
          end
          loop do
            txs = conn.select_rows("SELECT seq, xid::text FROM #{SCHEMA}.vs_transactions WHERE origin = #{origin} AND seq > #{from} AND seq <= #{applied} ORDER BY seq LIMIT #{BATCH}")
            break if txs.empty?
            rows = conn.select_rows(<<~SQL)
              SELECT t.name, c.id, c.op FROM #{SCHEMA}.vs_changes c JOIN #{SCHEMA}.vs_tables t ON t.num = c.tbl
              WHERE c.origin = #{origin} AND c.xid = ANY(ARRAY[#{txs.map { |_, xid| conn.quote(xid) }.join(', ')}]::xid8[])
              ORDER BY c.n
            SQL
            applied!(group(rows))
            from = txs.last.first
            conn.execute("UPDATE #{SCHEMA}.vs_hook_positions SET seq = #{from} WHERE origin = #{origin}")
            handled += txs.size
          end
        end
        report_conflicts!(conn)
        handled
      end

      # { "schema.table" => { created: [ids], updated: [ids], deleted: [ids] } }
      def group(rows)
        rows.group_by(&:first).transform_values do |list|
          by_id = list.to_h { |_, id, op| [ id, op ] } # the last change of each record
          ACTIONS.to_h { |op, action| [ action, by_id.select { |_, o| o == op }.keys ] }.reject { |_, ids| ids.empty? }
        end
      end

      # Signals and model hooks for applied changes.
      def applied!(changes)
        changes.each do |table, by_action|
          models_for(table).each do |model|
            ActiveRecord::Base.transaction do
              # a hook writes node-local data only (§9.9)
              ActiveRecord::Base.connection.execute("SET LOCAL vs.hook = 'on'")
              if !VueScaffold.replication_only? && model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded?
                by_action.each { |action, ids| VueScaffold::Live.changed_ids(model, ids, action.to_s) }
              end
              model.vs_on_replicated(by_action) if model.respond_to?(:vs_on_replicated)
            end
          rescue StandardError => e
            VueScaffold.debug("replication hook #{model.name}: #{e.class}: #{e.message}")
          end
        end
      end

      # Conflicts this node recorded (its writes lost, §9.7), each once, here:
      # - an audit entry on the record (when its model is audited);
      # - a record that went (it lost a unique value, or its parent was
      #   deleted elsewhere): a recycle-bin entry with its row, so it can be
      #   restored, and an email to whoever saved it last.
      def report_conflicts!(conn = ActiveRecord::Base.connection)
        me = Node.state(conn) or return 0
        rows = conn.select_rows("SELECT cid, kind, tbl, record_id, detail FROM #{SCHEMA}.vs_conflicts WHERE NOT reported ORDER BY cid LIMIT #{BATCH}")
        rows.each do |cid, kind, table, id, detail|
          report(me, kind, table, id, JSON.parse(detail || '{}')) unless VueScaffold.replication_only?
          conn.execute("UPDATE #{SCHEMA}.vs_conflicts SET reported = true WHERE cid = #{cid.to_i}")
        end
        rows.size
      end

      def report(me, kind, table, id, detail)
        model = models_for(table).find { |m| m.include?(VueScaffold::Auditable) }
        return unless model && id
        message = I18n.t("replication.conflicts.#{kind}", node: me[:node], key: Array(detail['key']).join(', '), default: '')
        return if message.empty?
        maker = VueScaffold::Audit.unscoped.where(item_type: model.name, item_id: id).where.not(event: 'conflict').reorder(:created_at).last&.operator
        if detail['row'].is_a?(Hash)
          # gone: the recycle bin keeps it, as a delete made here would
          record = model.instantiate(detail['row'])
          VueScaffold::Audit.generate(event: 'deleted', item_type: model.name, item_id: id, operator: 'replication',
                                      object_data: { attributes: record.vs_audit_attributes }, meta: { 'conflict' => kind })
          notify(maker, record, message)
        end
        VueScaffold::Audit.generate(event: 'conflict', item_type: model.name, item_id: id, operator: 'replication',
                                    message: message, meta: { 'conflict' => kind }.merge(detail.except('row')))
      rescue StandardError => e
        VueScaffold.debug("replication conflict #{kind} #{table} #{id}: #{e.class}: #{e.message}")
      end

      def notify(login, record, message)
        user = login && VueScaffold::User.unscoped.find_by(login: login)
        return unless user&.email.present?
        what = "#{record.class.model_name.human}: #{record.try(:to_label) || record.id}"
        VueScaffold::ReplicationMailer.conflict_notice(user.email, user.login, what, message, user.try(:locale).presence || I18n.locale.to_s).deliver_later
      end

      # The Active Record models of a table ("schema.table"; public tables
      # without their schema too).
      def models_for(table)
        @models ||= {}
        @models[table] ||= begin
          Rails.application.eager_load! if defined?(Rails) && !Rails.application.config.eager_load
          ActiveRecord::Base.descendants.reject(&:abstract_class?).select do |model|
            name = model.table_name.to_s
            name = "public.#{name}" unless name.include?('.')
            name == table
          rescue StandardError
            false
          end.reject { |model| model.superclass.respond_to?(:table_name) && !model.superclass.abstract_class? && model.superclass.table_name == model.table_name } # STI: the base class
        end
      end

      def reset! = (@models = nil)
    end
  end
end
