# Platform models: the behaviour of VueScaffold::Alert and
# VueScaffold::AlertEvent (app/models/vue_scaffold/alert.rb, alert_event.rb).
#
# The app's own alerts (docs/design/app-alerts.md): one row per alert, on
# (cleared_at null) or cleared, reopened when it comes back; its events the
# history. Written by VueScaffold::Alerts (raise!, clear!, the round) in SQL
# of their own, not through these models' saves.
#
# The page (Maintenance > Alerts) opens while app alerts are configured
# (config.alerts declares a check, a kind or recipients), asked at each
# request: an app configures the gem in to_prepare, after the gem's models
# load and its pages register, so the model is always a scaffold and its
# rule says no (no menu shown, every request refused) while alerts are off.
# Site admins only (not while simulating someone), reading, acknowledging
# (no more repeats until it clears) and clearing an event's alert by hand;
# both audited.
module VueScaffold::Models::Alert
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable

  LEVELS = %w[info warning critical].freeze
  PERMISSIONS = %w[read acknowledge clear].freeze
  LEVEL_SQL = "CASE alerts.level WHEN 'critical' THEN 3 WHEN 'warning' THEN 2 ELSE 1 END".freeze
  STATE_SQL = 'CASE WHEN alerts.cleared_at IS NOT NULL THEN 0 WHEN alerts.acknowledged_at IS NOT NULL THEN 1 ELSE 2 END'.freeze

  # Site admins (not while simulating someone): reading, acknowledging,
  # clearing; while app alerts are configured
  def self.allowed?(user, permission)
    VueScaffold.config.alerts.configured? && PERMISSIONS.include?(permission.to_s) &&
      user.is_a?(VueScaffold::User) && user.enabled && user.admin? && user.simulated_user.nil?
  end

  included do
    has_many :events, -> { order(:created_at) }, class_name: 'VueScaffold::AlertEvent', inverse_of: :alert, dependent: :delete_all # (no foreign key: see the migration)
    belongs_to :acknowledged_by, class_name: 'VueScaffold::User', optional: true

    scope :open, -> { where(cleared_at: nil) }

    # (the class's own rule, never grants: defined on it, so the Model module
    # scaffolding includes later doesn't replace it)
    def self.authorized_query(user, permission = 'read', _options = {}) = VueScaffold::Models::Alert.allowed?(user, permission) ? unscoped : none
    def self.authorized_for?(user, permission = 'read', _options = {}) = VueScaffold::Models::Alert.allowed?(user, permission)

    def self.vs_config
      {
        menu: { name: 'maintenance.alerts', parent: 'maintenance', i18n: 'activerecord.models.alert,2', label: 'Alerts', icon: 'fa-bell', order: 110 },
        actions: {
          create: false, update: false, delete: false, mark: false,
          # hidden: left out of the menu where it doesn't apply (cleared, acknowledged, a check's)
          acknowledge: { icon: 'fa-check', confirm: true, hidden: true, label: :'alerts.actions.acknowledge', order: 1, type: 'member' },
          clear: { icon: 'fa-eraser', confirm: true, hidden: true, label: :'alerts.actions.clear', order: 2, type: 'member' }
        },
        list: { columns: %i[state level message node opened_at notified_at] },
        show: { columns: %i[state level message key node check_name about details opened_at notified_at acknowledged_at acknowledged_by cleared_at history id] },
        columns: {
          state: { css_class: 'vs-center', sort_sql: STATE_SQL },
          level: { css_class: 'vs-center', sort_sql: LEVEL_SQL, form_ui: :select, search_ui: :select,
                   options: { select: LEVELS.to_h { |level| [ level, :"alerts.levels.#{level}" ] } } },
          details: { css_class: 'vs-wrap' },
          history: { css_class: 'vs-wrap' }
        },
        search: { text: %i[message key kind node] },
        sorting: { state: :desc, level: :desc, opened_at: :desc }
      }
    end

    scaffold :private # (always: whether it opens is asked at each request, allowed?)
  end

  class_methods do
    def acknowledge_authorized_for?(user, record = nil, _options = {})
      VueScaffold::Models::Alert.allowed?(user, 'acknowledge') && (record.nil? || (record.cleared_at.nil? && record.acknowledged_at.nil?))
    end

    # an event's only: a check's comes back at its next run while still true
    def clear_authorized_for?(user, record = nil, _options = {})
      VueScaffold::Models::Alert.allowed?(user, 'clear') && (record.nil? || (record.cleared_at.nil? && record.check_name.nil?))
    end

    # An event alert (VueScaffold::Alerts.raise!, clear!): opened or updated;
    # never raises
    def raise!(key, message, level: nil, details: nil, record: nil) = VueScaffold::Alerts.raise!(key, message, level: level, details: details, record: record)
    def clear!(key) = VueScaffold::Alerts.clear!(key)

    # Is the alert `key` on (this node's, for a node kind)?
    def open?(key) = unscoped.open.exists?(id: VueScaffold::Alerts.id_for(key.to_s))
  end

  def on? = cleared_at.nil?

  # the record it's about, when it still exists
  def record
    return nil if record_type.blank? || record_id.blank?
    record_type.safe_constantize&.unscoped&.find_by(id: record_id)
  end

  def to_label = message.to_s.truncate(60)

  module ScaffoldColumns
    def alert_state_column(record, _config)
      return { style: nil, value: I18n.t('alerts.states.cleared') } if record.cleared_at
      return { style: 'is-warning', value: I18n.t('alerts.states.acknowledged') } if record.acknowledged_at
      { style: 'is-danger', value: I18n.t('alerts.states.on') }
    end

    def alert_level_column(record, _config)
      style = { 'critical' => 'is-danger', 'warning' => 'is-warning' }[record.level]
      { style: style, value: I18n.t("alerts.levels.#{record.level}", default: record.level.to_s) }
    end

    # the record it's about: its kind and label (gone: its type and id)
    def alert_about_column(record, _config)
      item = record.record
      return { style: nil, value: record.record_type ? "#{record.record_type} #{record.record_id}" : '-' } unless item
      kind = item.class.respond_to?(:model_name) ? item.class.model_name.human : item.class.name
      { style: nil, value: "#{kind}: #{item.respond_to?(:to_label) ? item.to_label : item.id}" }
    end

    def alert_details_column(record, _config)
      details = record.details.presence
      { style: nil, value: details ? details.map { |key, value| "#{key}: #{value.is_a?(String) ? value : value.to_json}" }.join('; ') : '-' }
    end

    # its events: when, what, where, who (the first 100)
    def alert_history_column(record, _config)
      lines = record.events.includes(:user).limit(100).map do |event|
        [ I18n.l(event.created_at.in_time_zone, format: :short), I18n.t("alerts.events.#{event.event}", default: event.event), event.node, event.user&.to_label ].compact.join(' · ')
      end
      { style: nil, value: lines.join('; ').presence || '-' }
    end
  end

  module ScaffoldActions
    # No more repeats until it clears (its emails' "still on")
    def action_acknowledge
      return halt(:not_found) unless @record
      return unauthorized unless @model.acknowledge_authorized_for?(@user, @record)
      done = VueScaffold::Alerts.acknowledge!(@record, @current_user || @user)
      return halt(:conflict) unless done
      VueScaffold::Audit.generate(event: :security, item_type: @model.name, item_id: @record.id, message: 'alert_acknowledged', meta: { key: @record.key })
      @status = I18n.t('alerts.texts.acknowledged')
      @json['_message_'] = { css_class: 'is-success', text: I18n.t('alerts.texts.acknowledged') }
      @json['_refresh_'] = true
      respond(@json, :ok)
    end

    # An event's alert cleared by hand (its end emailed, if it was emailed)
    def action_clear
      return halt(:not_found) unless @record
      return unauthorized unless @model.clear_authorized_for?(@user, @record)
      done = VueScaffold::Alerts.clear_row(@record.id, event: 'cleared_by_hand', user: @current_user || @user)
      return halt(:conflict) unless done
      VueScaffold::Audit.generate(event: :security, item_type: @model.name, item_id: @record.id, message: 'alert_cleared', meta: { key: @record.key })
      @status = I18n.t('alerts.texts.cleared')
      @json['_message_'] = { css_class: 'is-success', text: I18n.t('alerts.texts.cleared') }
      @json['_refresh_'] = true
      respond(@json, :ok)
    end
  end
end

module VueScaffold::Models::AlertEvent
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable

  EVENTS = %w[opened reopened expired cleared cleared_by_hand emailed repeated acknowledged].freeze

  included do
    belongs_to :alert, class_name: 'VueScaffold::Alert', inverse_of: :events, optional: true
    belongs_to :user, class_name: 'VueScaffold::User', optional: true
  end

  def to_label = event
end
