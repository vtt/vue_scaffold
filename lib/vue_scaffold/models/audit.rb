# Platform model: the behaviour of VueScaffold::Audit
# (app/models/vue_scaffold/audit.rb includes it).
module VueScaffold::Models::Audit
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable

  # entries that hold a whole row, so a record can go back to it
  RESTORABLE_EVENTS = %w[created updated restored].freeze

  included do
    # UUIDv7: the table is partitioned on id by month (VueScaffold::AuditPartitions)
    before_create { self.id ||= SecureRandom.uuid_v7 }

    belongs_to :user, inverse_of: :audits, required: false

    belongs_to :item, polymorphic: true, required: false

    belongs_to :parent, class_name: 'VueScaffold::Audit', required: false, inverse_of: :children

    has_many :children, class_name: 'VueScaffold::Audit', foreign_key: 'parent_id', inverse_of: :parent

    scope :creates, -> { where(event: 'created') }

    scope :deletes, -> { where(event: 'deleted') }

    scope :expunges, -> { where(event: 'expunged') }

    scope :restores, -> { where(event: 'restored') }

    scope :security, -> { where(event: 'security') }

    scope :updates, -> { where(event: 'updated') }

    default_scope { order("audits.created_at DESC") }

    scaffold :private
  end

  class_methods do
    # An audit entry accompanies a change its item already signals.
    def vs_live_parents? = false

    # Visitors see what changed, never who changed it, nor from where.
    def vs_visitor_hidden_columns = super + %w[operator location ip_address node]

    # The Node column: the node an entry was written on (replication, §6.4: a
    # version's low 10 bits are its origin; an entry is written once, so its
    # version is its insert's). Shown only with another active node: alone,
    # every entry is this node's.
    def authorized_column_for?(user, permission = 'read', col)
      return false if col.to_s == 'node' && !node_column?
      super
    end

    NODE_COLUMN_FOR = 30 # seconds: whether there's another node, asked again after
    def node_column?
      @node_column = nil if @node_column_at.nil? || Process.clock_gettime(Process::CLOCK_MONOTONIC) - @node_column_at > NODE_COLUMN_FOR
      return @node_column unless @node_column.nil?
      @node_column_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @node_column = VueScaffold::Replication.enabled? && column_names.include?('__vs_sync__') &&
                     VueScaffold::Replication::Node.peers(connection).any?
    rescue StandardError
      @node_column = false
    end

    # { origin => node name }, the gone ones too (their entries still name them)
    def node_names = connection.select_rows("SELECT origin, node FROM #{VueScaffold::SCHEMA}.vs_nodes").to_h { |origin, node| [ origin.to_i, node ] }

    def audit_node_sql = "(SELECT n.node FROM #{VueScaffold::SCHEMA}.vs_nodes n WHERE n.origin = ((audits.__vs_sync__->>'_')::bigint & 1023))"

    # Users see the audit trail of what they may read:
    # - audits of existing records the record's model lets them read (its own
    #   authorized_query, so custom rules and parent chains apply)
    # - the history of deleted records they could read where those records
    #   lived (the recycle bin's placement rule, on the deleted record's last
    #   attributes); models with their own rules and no such placement keep
    #   deleted records' history to admins
    # Visitors the same, by the Anonymous group's grants.
    def authorized_query(user, permission = 'read', options = {})
      return self.none if permission.to_s != 'read'
      user = VueScaffold.principal(user)
      return self.none unless VueScaffold.principal?(user)
      user = user.simulated_user if user.simulated_user
      return self.none unless user.enabled
      return self.unscoped if user.admin?
      VueScaffold.cache_fetch('authorized_query', self.name, user.authorization_cache_key, permission) do
        audited_models.reduce(self.none) do |query, model|
          readable = model.authorized_query(user, 'read')
          unless VueScaffold.denied_query?(readable)
            ids = readable.unscope(:order).select(Arel.sql("#{model.quoted_table_name}.#{model.connection.quote_column_name(model.primary_key)}"))
            query = query.or(self.unscoped.where(item_type: model.vs_audit_item_types).where("audits.item_id IN (#{ids.to_sql})")) # (what it was recorded as before, too)
          end
          if deleted_history_placeable?(model)
            # (a deletion since recovered: the record's own rules again)
            deleted = model.recycle_scope(user, self.unscoped.where(item_type: model.name, event: 'deleted').where("(audits.meta ->> 'recycled') IS DISTINCT FROM 'recovered'"), 'read')
            query = query.or(self.unscoped.where(item_type: model.vs_audit_item_types).where("audits.item_id IN (#{deleted.select(:item_id).to_sql})")) unless VueScaffold.denied_query?(deleted)
          end
          query
        end
      end.unscope(:order) # (also called through associations, which order)
    end

    # models whose changes are audited (and that have read rules)
    def audited_models
      VueScaffold::Paths.registry.values.select { |m| m.include?(VueScaffold::Auditable) && m.respond_to?(:authorized_query) && m != self }
    end

    # whether a deleted record's place can be judged from its attributes: the
    # permission framework's models, or models with their own recycle rule
    def deleted_history_placeable?(model)
      return false unless model.respond_to?(:recycle_scope)
      !VueScaffold::NON_PERMISSIBLES.include?(model.name) || model.method(:recycle_scope).owner != VueScaffold::Model::ClassMethods
    end

    def clear
      self.data.clear
    end

    def data
      Thread.current[:audit_data] ||= {}
    end

    def disable(&block)
      nesting_disable = data[:disabled]
      data[:disabled] = true
      yield
    ensure
      data[:disabled] = false unless nesting_disable
    end

    def nesting(from_last = true, &block)
      last = data[:last]
      data[:nesting] ||= []
      data[:nesting].push(data[:last]) if from_last
      yield
    ensure
      data[:nesting].pop if from_last
      data.delete(:nesting) if data[:nesting].count == 0
      data[:last] = last
    end

    def generate(event:, item_type:, item_id:, parent_id: nil, object_data: nil, meta: nil, message: nil, operator: nil, api: nil, ip_address: nil, location: nil, timestamp: nil, persisted: true)
      api ||= self.data[:api]
      meta = (self.data[:message_meta] || {}).merge(meta || {}) if message.nil? && self.data[:message] && self.data[:message_meta] # (the message's values with it: Audit.set(message:, message_meta:))
      message ||= self.data[:message]
      operator ||= (self.data[:operator] || self.data[:user_login])
      ip_address ||= self.data[:ip_address]
      location ||= VueScaffold.ip_location(ip_address)
      timestamp ||= Time.now
      parent_id = self.data[:nesting].last.try(:id) if parent_id.nil? && self.data.key?(:nesting)
      audit = VueScaffold::Audit.new(id: SecureRandom.uuid_v7, event: event.to_s, item_type: item_type, item_id: item_id, ip_address: ip_address, location: location, operator: operator, created_at: timestamp)
      audit.parent_id = parent_id if parent_id
      audit.api = api if api
      audit.message = message if message
      audit.data = object_data if object_data
      audit.meta = meta if meta
      VueScaffold.trusted_write { audit.save! } if persisted # the trail, written by the platform
      self.data[:message] = nil
      self.data[:message_meta] = nil
      self.data[:last] = audit
    end

    def nested_children_ids(parent_ids, item_type = nil, event = nil)
      query = VueScaffold::Audit.unscoped.reorder(:created_at).where(parent_id: parent_ids)
      query = query.where(item_type: item_type) if item_type
      query = query.where(event: event) if event
      ids = query.pluck(:id)
      return ids if ids.length == 0
      ids = ids + nested_children_ids(ids, item_type, event)
    end

    # The Data column as shown: the model's name (this language's; the
    # scaffolded models), else its class
    def audit_data_label_sql
      names = VueScaffold::Paths.registry.values.filter_map { |model| [ model.name, model.model_name.human ] rescue nil }
      return 'audits.item_type' if names.empty?
      quote = ->(text) { VueScaffold.sql_text(text, connection) }
      "(CASE audits.item_type #{names.map { |klass, label| "WHEN #{quote.(klass)} THEN #{quote.(label)}" }.join(' ')} ELSE audits.item_type END)"
    end

    # The Operator column searched as shown (operator_name): its operator,
    # else a visitor's (an address) or the system's
    def audit_operator_search_sql
      anonymous = VueScaffold.sql_text(I18n.t('security.texts.anonymous', default: 'Anonymous'), connection)
      system = VueScaffold.sql_text(I18n.t('audit.texts.system'), connection)
      "COALESCE(NULLIF(audits.operator, ''), CASE WHEN audits.ip_address IS NOT NULL THEN #{anonymous} ELSE #{system} END)"
    end

    # Who an entry names: its operator; with none, a visitor (the Anonymous
    # group: a request's address, nobody's login) or the system (no request:
    # a job, a task)
    def operator_name(operator, ip_address)
      return operator if operator.present?
      ip_address.present? ? I18n.t('security.texts.anonymous', default: 'Anonymous') : I18n.t('audit.texts.system')
    end

    def set(options)
      return unless options.is_a?(Hash)
      if block_given?
        old_data = data.dup
        data.merge!(options)
        yield
        data.clear
        data.merge!(old_data)
      else
        data.merge!(options)
      end
    end

    # An entry's message, translated, with the values it names (kept in its
    # meta: a retention removal's month, entries and months), escaped
    MESSAGE_VALUES = %w[month entries months provider device secrets rows file search].freeze

    # its message in words, with its values (meta's, as written then: never
    # looked up again, an audit doesn't change; provider: a single sign-on
    # provider's name, VueScaffold::SSO.audit_meta; none, an older entry:
    # "SSO"; device: a remembered device, VueScaffold::TrustedDevice.audit_meta)
    def message_text(record)
      values = (record.meta.is_a?(Hash) ? record.meta.slice(*MESSAGE_VALUES) : {}).to_h do |key, value|
        [ key.to_sym, ERB::Util.h(value.is_a?(Integer) ? ActiveSupport::NumberHelper.number_to_delimited(value) : value.to_s) ]
      end
      values[:provider] ||= 'SSO'
      values[:device] ||= I18n.t('audit.texts.device_unknown') # (an older entry: none written)
      I18n.t(record.message, scope: [ :audit, :messages ], default: record.message.humanize, **values)
    end

    # Lists show top-level entries unless nested or refreshing one row.
    def vs_list_scope(nesting:, params:)
      where(parent_id: nil) if nesting.nil? && !params.key?('id')
    end

    def details_authorized_for?(user, record = nil, options = {})
      return true if user.try(:admin?)
      (record || VueScaffold::Audit).authorized_for?(user, 'read', options)
    end

    # Restoring a version: from a record's own audit list (nested), on an
    # entry that holds a whole row of a record that still exists (deleted
    # records come back through the recycle bin), with update on the record.
    # Restoring is allowed (restore_permitted?). In a list's menu (row flags,
    # which pass constraints) it is also left out when it would change
    # nothing: a version like the record as it is now. Called directly, the
    # action answers that it is already as in this version.
    def restore_authorized_for?(user, record = nil, options = {})
      return false unless restore_permitted?(user, record, options)
      return true unless record && options.key?(:constraints)
      restore_values(user, record).any?
    end

    # Restoring is allowed: from a record's own audit list, on an entry that
    # holds a whole row of a record that still exists, with update on it.
    def restore_permitted?(user, record = nil, options = {})
      return false if record && !RESTORABLE_EVENTS.include?(record.event)
      return false if options.key?(:nesting) && (options[:nesting].nil? || options[:nesting]['association'] != 'audits')
      return true unless record
      item = record.item
      return false unless item && record.data.is_a?(Hash) && record.data['attributes'].is_a?(Hash)
      # the item's own rules (options belong to the audit list: constraints are audit ids)
      item.respond_to?(:authorized_for?) ? item.authorized_for?(user, 'update') : true
    end

    # { column => value } a restore of the entry would put back: the entry's
    # values that differ from the record now, in the columns restorable for
    # this user (a file also when only its name or type differ).
    def restore_values(user, record, item = record.item)
      snapshot = record.data.is_a?(Hash) ? VueScaffold::Attachments.restore_attributes(record.item_type.safe_constantize || item.class, record.data['attributes']) : nil
      return {} unless item && snapshot.is_a?(Hash)
      model = item.class
      files = VueScaffold::Attachments.columns(model)
      then_meta = VueScaffold::Attachments.meta_of(snapshot[VueScaffold::Auditable::COLUMN])
      snapshot.slice(*restorable_columns(user, model)).reject do |column, value|
        same = item[column] == model.type_for_attribute(column).cast(value)
        same && (!files.key?(column) || then_meta[column] == VueScaffold::Attachments.meta(item, column)&.except(VueScaffold::Attachments::LINK_SECRET))
      end
    end

    # A restore's files come back with their names, types and sizes (the
    # entry's __vs_data__ files; created_by/updated_by stay as they are).
    def restore_file_meta(record, item, columns)
      then_meta = VueScaffold::Attachments.meta_of(record.data.dig('attributes', VueScaffold::Auditable::COLUMN))
      (columns & VueScaffold::Attachments.columns(item.class).keys).each { |col| VueScaffold::Attachments.write_copied_meta(item, col, then_meta[col]) }
    end

    # What a restore may put back: the columns of the model's update form
    # (belongs_to as their foreign keys) that this user may change and that
    # still exist; never secrets, ids, timestamps or the lock version.
    def restorable_columns(user, model)
      config = model.vs_normalized_config
      columns = (config.dig('update', 'columns') || []).map do |col|
        assoc = model.reflections[col.to_s]
        assoc && assoc.macro == :belongs_to ? assoc.foreign_key.to_s : col.to_s
      end
      skip = %w[id created_at updated_at] + [ model.locking_column, VueScaffold::Auditable::COLUMN ] + model.vs_secret_columns
      columns.uniq.select do |column|
        model.columns_hash.key?(column) && !skip.include?(column) &&
          !(model.respond_to?(:authorized_column_for?) && # (a belongs_to's rule may name the association or its key: both asked)
            !VueScaffold::Model.column_aliases(model, column).all? { |name| model.authorized_column_for?(user, 'update', name) })
      end
    end

    def vs_config
      {
        menu: [
          { name: 'maintenance', i18n: 'menu.maintenance', label: 'Maintenance', icon: 'fa-tools', order: 8000 },
          { name: 'maintenance.audits', parent: 'maintenance', i18n: 'activerecord.models.audit,2', label: 'Audits', icon: 'fa-feather', order: 100 }
        ],
        actions: {
          create: false, update: false, mark: false, delete: false,
          details: { menu: false }, # (an entry's details: the list's tooltip)
          # preview: the confirm dialog shows what changes; hidden: left out of
          # the menu where it doesn't apply (security events, the current version)
          restore: { icon: 'fa-history', confirm: true, preview: true, hidden: true, label: :'audit.actions.restore', order: 1, type: 'member' },
        },
        list: {
          columns: [ :created_at, :location, :node, :operator, :event, :data, :children ]
        },
        show: {
          columns: [ :id, :data, :event, :operator, :location, :node, :api, :message, :created_at ]
        },
        columns: {
          location: { css_class: 'vs-center' },
          node: { css_class: 'vs-center', search_sql: audit_node_sql, sort_sql: audit_node_sql }, # (where it was written: replication's)
          event: {
            css_class: 'vs-center',
            form_ui: :select,
            options: {
              select: { 'created' => :'audit.events.created', 'deleted' => :'audit.events.deleted', 'expunged' => :'audit.events.expunged', 'restored' => :'audit.events.restored', 'recovered' => :'audit.events.recovered', 'retention' => :'audit.events.retention', 'security' => :'audit.events.security', 'updated' => :'audit.events.updated' }
            },
            search_ui: :select
          },
          children: { css_class: '', search_sql: 'audits.message', show_nested_column: true },
          data: { ui: :string, css_class: 'vs-center', search_sql: "concat_ws(' ', audits.item_type, #{audit_data_label_sql})", sort_sql: audit_data_label_sql }, # (its hook shows the model's name: searched by it, or the class; sorted by it)
          operator: { search_sql: audit_operator_search_sql, sort_sql: audit_operator_search_sql }, # (as shown: none, a visitor's or the system's)
          api: { search_any: true } # (the API path an entry was made through: any, none, one)
        },
        # the screen opens without what came through an API (tools polling
        # and syncing: most of the trail); Further options shows it
        search: { text: [ :operator, :event, :message, :item_type ], optional_columns: [ :api ], defaults: { api: { operator: 'is_null' } } },
        sorting: { created_at: :desc }
      }
    end
  end

  def next
    audit = VueScaffold::Audit.where(item_type: self.item_type, item_id: self.item_id).where('created_at > ?', self.created_at).reorder(:created_at).first
    audit == self ? nil : audit
  end

  def previous
    audit = VueScaffold::Audit.where(item_type: self.item_type, item_id: self.item_id).where('created_at < ?', self.created_at).reorder(:created_at).last
    audit == self ? nil : audit
  end

  # this is to provide compatibility for both Integer Id and UUID Id models
  def item
    klass = self.item_type.safe_constantize
    if klass
      (klass.columns_hash['id'].type == :uuid ? klass.find_by(id: self.item_id) : klass.find_by(uuid: self.item_id)) rescue nil
    end
  end

  def reify
    return nil unless self.data.key?('attributes')
    @item ||= (model = self.item_type.constantize; model.new(VueScaffold::Attachments.restore_attributes(model, (self.data['attributes'] || {}).slice(*model.column_names)))) rescue nil
    @item
  end

  def to_label
    "#{self.event}/#{self.item_type}/#{self.item_id}"
  end

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    # Who acted: the entry's own columns (entries are never rewritten: a
    # recovery or an expunge is an entry of its own)
    def audit_actor(record)
      [ record.operator, record.location, record.ip_address ]
    end

    def audit_location_column(record, config)
      # the resolved place, else the IP address (empty for none, loopback or invalid)
      _, location, ip = audit_actor(record)
      { style: nil, value: location.presence || VueScaffold.displayable_ip(ip).to_s }
    end

    # the node it was written on: its version's origin, by name
    def audit_node_column(record, config)
      version = record.has_attribute?('__vs_sync__') ? record['__vs_sync__'] : nil
      version = (JSON.parse(version) rescue nil) if version.is_a?(String)
      origin = version.is_a?(Hash) && version['_'] ? version['_'].to_i & 1023 : nil
      @audit_node_names ||= VueScaffold::Audit.node_names
      { style: nil, value: (origin && @audit_node_names[origin]).to_s }
    end

    def audit_event_column(record, config)
      event = I18n.t(record.event, scope: [:audit, :events], default: record.event)
      { style: nil, value: event, html: %(<span class="vs-tooltip-target" title="#{ERB::Util.h(record.event)}">#{ERB::Util.h(event)}</span>) }
    end

    def audit_operator_column(record, config)
      operator, _, ip = audit_actor(record)
      { style: nil, value: VueScaffold::Audit.operator_name(operator, ip) }
    end

    def audit_children_column(record, config)
      output = { style: nil, value: '' }
      # any below it: the page's count (one query for all its rows; a cascade's
      # thousands never loaded to say so), else asked
      counted = @count_maps.is_a?(Hash) && @count_maps['children'].is_a?(Hash) ? @count_maps['children'][record.id].to_i.positive? : record.children.exists?
      if counted
        output[:link] = "#{I18n.t('audit.messages.more')} &#8628;"
      elsif record.message
        output[:html] = %(<span class="vs-tooltip-target" title="#{record.message.humanize(capitalize: false)}">#{VueScaffold::Audit.message_text(record)}</span>)
      else
      end
      output
    end

    def audit_data_column(record, config)
      output = { style: nil, value: record.item_type.safe_constantize.try(:model_name).try(:human) }
      output[:tooltip] = { url: VueScaffold::Audit.vs_member_path('details', id: record.id) } if record.item_type.safe_constantize.try(:vs_scaffolded?)
      output
    end

    def audit_message_show_column(record, config)
      "#{VueScaffold::Audit.message_text(record)} [#{record.message}]" if record.message.to_s.length > 0
    end
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    # The record an entry is about, as it was then. A recovery or an expunge
    # points to the deletion it closed (data: audit_id, and the record's
    # label then): that deletion's record, and when and by whom it was
    # deleted. With the deletion gone (the audit retention), a recovered
    # record as it is now, else the label kept.
    def action_details
      if @record
        pointer = @record
        if pointer.data.key?('audit_id')
          @record = VueScaffold::Audit.find_by(id: pointer.data['audit_id'])
          if @record.nil? && RECYCLE_EVENTS.include?(pointer.event)
            return unauthorized unless pointer.authorized_for?(@user, 'read')
            return details_of_closed(pointer)
          end
        end
        return halt(:not_found) unless @record # (an entry pointing at one gone)
        @audit = @record
        @model = @record.item_type.safe_constantize
        use_model_columns(@model) if @model
        return unauthorized if @record.respond_to?(:authorized_for?) && !@record.authorized_for?(@user, 'read')
        changes = @record.data['changes']
        @record = @record.item || @record.reify
        return halt(:ok) unless @model && @record && @model.try(:vs_scaffolded?)
        return halt(:ok) if @record.respond_to?(:authorized_for?) && !@record.authorized_for?(@user, 'read')
        @config = @model.vs_normalized_config.deep_dup
        components = get_show_components
        if changes
          components.each do |c|
            c['label'] = "<span class='has-text-danger'>#{c['label']}</span>" if changes.key?(c['column']) || (@model.reflections.key?(c['column']) && changes.key?(@model.reflections[c['column']].foreign_key))
          end
        end
        if RECYCLE_EVENTS.include?(pointer.event) && @audit.event == 'deleted'
          components << { label: I18n.t('audit.texts.deleted_at'), value: @audit.created_at, ui: :datetime } # (labels are text)
          components << { label: I18n.t('audit.texts.deleted_by'), value: VueScaffold::Audit.operator_name(*audit_actor(@audit).values_at(0, 2)), ui: :string } unless VueScaffold.visitor?(@user) # (visitors: nobody's name)
        end
        respond({ components: components }, :ok)
      else
        halt(:not_found)
      end
    end

    RECYCLE_EVENTS = %w[recovered expunged].freeze

    # A recovery or an expunge whose deletion is gone: the recovered record as
    # it is now (when the user may read it), else the record's label then
    def details_of_closed(pointer)
      model = pointer.item_type.safe_constantize
      live = pointer.item if pointer.event == 'recovered' && model.try(:vs_scaffolded?)
      if live && (!live.respond_to?(:authorized_for?) || live.authorized_for?(@user, 'read'))
        @model = model
        use_model_columns(@model)
        @record = live
        @config = @model.vs_normalized_config.deep_dup
        return respond({ components: get_show_components }, :ok)
      end
      label = pointer.data['label'].to_s
      return halt(:not_found) if label.empty?
      respond({ components: [ { label: (model.try(:model_name)&.human || pointer.item_type).to_s, value: label, ui: :string } ] }, :ok)
    end

    # Puts a record back to the version an audit entry holds: an ordinary
    # edit, saved with validations, the lock version, authorization and live
    # updates, and recorded as a "restored" entry (so it can be undone).
    # Only what users edit is restored: the model's update form columns they
    # may change; never ids, timestamps, the lock version, columns added or
    # dropped since, or secrets (they are not in the trail).
    #
    # With _preview_ it changes nothing and answers what it would do, for the
    # confirm dialog: _preview_ { changes, text (HTML), lock_version }. The
    # confirmed restore sends that lock version back (_item_lock_version_):
    # an edit made in between is a conflict, not overwritten.
    def action_restore
      audit = @record
      item = audit&.item
      snapshot = audit&.data.is_a?(Hash) ? audit.data['attributes'] : nil
      return halt(:not_found) unless item && snapshot.is_a?(Hash) && VueScaffold::Models::Audit::RESTORABLE_EVENTS.include?(audit.event)
      return unauthorized unless VueScaffold::Audit.restore_permitted?(@user, audit) # (same as the record now: answered below)
      model = item.class
      preview = params['_preview_'].present? && params['_preview_'].to_s != 'false'
      values = VueScaffold::Audit.restore_values(@user, audit, item)
      label = "#{model.model_name.human.downcase} '#{item.to_label}'"
      if values.empty?
        @status = I18n.t('audit.texts.restore_unchanged', label: label)
        @json['_preview_'] = { 'changes' => 0, 'text' => ERB::Util.h(@status), 'lock_version' => item.try(:lock_version) } if preview
        return respond(@json, :ok)
      end
      lock_version = item.try(:lock_version)
      before = values.keys.to_h { |column| [ column, vs_restore_value(model, column, item[column], item) ] }
      item.assign_attributes(values)
      VueScaffold::Audit.restore_file_meta(audit, item, values.keys)
      return unauthorized if item.respond_to?(:authorized_for?) && !item.authorized_for?(@user, 'update') # where it would go
      rows = values.keys.map { |column| [ vs_restore_label(model, column), before[column], vs_restore_value(model, column, item[column], item) ] }
      if preview
        problems = item.valid? ? [] : item.errors.full_messages
        @json['_preview_'] = { 'changes' => rows.size, 'text' => vs_restore_preview_html(audit, rows, problems), 'lock_version' => lock_version }
        return respond(@json, :ok)
      end
      item.lock_version = params['_item_lock_version_'].to_i if params['_item_lock_version_'].present? && item.respond_to?(:lock_version=)
      saved = false
      VueScaffold::Audit.set(restoring: { item: [ model.name, item.id ], audit_id: audit.id }) { saved = item.save }
      if saved
        @status = I18n.t('audit.texts.restored', label: label)
        @json['_message_'] = { css_class: 'is-success', label: @status, text: rows.map { |name, from, to| "#{ERB::Util.h(name)}: #{vs_restore_html(from)} → #{vs_restore_html(to)}" }.join('<br>') }
        @json['_refresh_'] = 'parent'
        respond(@json, :ok)
      else
        @json['_message_'] = { css_class: 'is-danger', label: I18n.t('audit.texts.restore_failed', label: label), text: item.errors.full_messages.map { |m| ERB::Util.h(m) }.join('<br>') }
        respond(@json, :ok)
      end
    rescue ActiveRecord::StaleObjectError
      @json['_message_'] = { css_class: 'is-warning', label: I18n.t('audit.texts.restore_failed', label: label), text: I18n.t('scaffold.texts.record_changed') }
      respond(@json, :conflict)
    rescue ActiveRecord::RecordNotUnique
      @json['_message_'] = { css_class: 'is-danger', label: I18n.t('audit.texts.restore_failed', label: label), text: I18n.t('errors.messages.taken', default: 'has already been taken') }
      respond(@json, :ok)
    end

    private

    # A field's name in the preview: a belongs_to key is named by its association.
    def vs_restore_label(model, column)
      assoc = model.reflect_on_all_associations(:belongs_to).find { |a| a.foreign_key.to_s == column && !a.polymorphic? }
      model.human_attribute_name(assoc ? assoc.name : column)
    end

    # A value as people read it: the label of the record a key points to,
    # lists joined, nothing shown as "—", long text shortened.
    def vs_restore_value(model, column, value, record = nil)
      if VueScaffold::Attachments.binary?(model, column) || VueScaffold::Attachments.column?(model, column) # a file: its name and size
        return VueScaffold::Attachments.describe(model, column, value, record && VueScaffold::Attachments.meta(record, column)) || '—'
      end
      assoc = model.reflect_on_all_associations(:belongs_to).find { |a| a.foreign_key.to_s == column && !a.polymorphic? }
      if assoc && value.present?
        associated = assoc.klass.unscoped.find_by(assoc.klass.primary_key => value)
        value = associated ? (association_readable?(associated) ? associated.to_label : nil) : value # (a record they can't read: no name)
      end
      return I18n.t(value ? 'audit.texts.restore_yes' : 'audit.texts.restore_no') if value == true || value == false
      return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone) || value.is_a?(DateTime) # shown in the browser's time zone
      value = value.join(', ') if value.is_a?(Array)
      value = value.to_json if value.is_a?(Hash)
      value = I18n.l(value) if value.is_a?(Date)
      value.nil? || value == '' ? '—' : value.to_s.truncate(120)
    end

    # HTML for a value: a time as <time datetime>, which the browser shows
    # in its own time zone (VsDialog), like the lists do.
    def vs_restore_html(value)
      return ERB::Util.h(value.to_s) unless value.respond_to?(:iso8601)
      %(<time datetime="#{value.utc.iso8601}">#{ERB::Util.h(I18n.l(value.utc, format: :short))} UTC</time>)
    end

    def vs_restore_preview_html(audit, rows, problems)
      h = ->(text) { ERB::Util.h(text.to_s) }
      version = "#{h.(I18n.t("audit.events.#{audit.event}", default: audit.event))} #{vs_restore_html(audit.created_at)}"
      version << " (#{h.(VueScaffold::Audit.operator_name(audit.operator, audit.ip_address))})" unless VueScaffold.visitor?(@user) # (visitors: nobody's name)
      html = +"<p>#{I18n.t('audit.texts.restore_preview', version: version, default: 'Back to the version %{version}:')}</p>"
      html << '<table class="table is-narrow is-fullwidth vs-restore-preview"><thead><tr>'
      html << "<th>#{h.(I18n.t('audit.texts.restore_field', default: 'Field'))}</th><th>#{h.(I18n.t('audit.texts.restore_now', default: 'Now'))}</th><th>#{h.(I18n.t('audit.texts.restore_then', default: 'Restored'))}</th></tr></thead><tbody>"
      rows.each { |name, from, to| html << "<tr><td>#{h.(name)}</td><td>#{vs_restore_html(from)}</td><td><strong>#{vs_restore_html(to)}</strong></td></tr>" }
      html << '</tbody></table>'
      html << "<p class=\"has-text-danger\">#{h.(I18n.t('audit.texts.restore_problems', default: 'It cannot be saved as it is:'))} #{problems.map { |m| h.(m) }.join('; ')}</p>" if problems.any?
      html << "<p>#{h.(I18n.t('audit.texts.restore_undo', default: 'The change is recorded and can be undone by restoring the version before it.'))}</p>"
      html
    end
  end
end
