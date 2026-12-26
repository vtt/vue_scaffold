# Platform models: the behaviour of VueScaffold::Alert and
# VueScaffold::AlertEvent (app/models/vue_scaffold/alert.rb, alert_event.rb).
#
# The app's own alerts (docs/design/app-alerts.md): one row per alert, on
# (cleared_at null) or cleared, reopened when it comes back; its events the
# history. Written by VueScaffold::Alerts (raise!, clear!, the round) in SQL
# of their own, not through these models' saves.
module VueScaffold::Models::Alert
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable

  LEVELS = %w[info warning critical].freeze

  included do
    has_many :events, -> { order(:created_at) }, class_name: 'VueScaffold::AlertEvent', inverse_of: :alert, dependent: :delete_all
    belongs_to :acknowledged_by, class_name: 'VueScaffold::User', optional: true

    scope :open, -> { where(cleared_at: nil) }
  end

  class_methods do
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
end

module VueScaffold::Models::AlertEvent
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable

  EVENTS = %w[opened reopened expired cleared cleared_by_hand emailed repeated acknowledged].freeze

  included do
    belongs_to :alert, class_name: 'VueScaffold::Alert', inverse_of: :events
    belongs_to :user, class_name: 'VueScaffold::User', optional: true
  end

  def to_label = event
end
