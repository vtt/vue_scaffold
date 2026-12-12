# Platform model: the behaviour of VueScaffold::Configuration
# (app/models/vue_scaffold/configuration.rb includes it).
#
# A setting's value is stored as a string; its category says what it holds:
# boolean, integer, float, string or json. The value is checked against the
# category and saved in a standard form ("yes" -> "true", JSON pretty-printed),
# and the edit form shows the input for it (a checkbox, a number, text).
module VueScaffold::Models::Configuration
  extend ActiveSupport::Concern

  CATEGORIES = %w[boolean integer float string json].freeze

  # The gem's own settings: created with their category, default and
  # description when missing (seed!, on the first request). A host's own
  # settings are created when its code first reads them.
  # (descriptions: translation keys, configuration.descriptions.<name>)
  SETTINGS = {
    'audits_retention_months' => { category: 'integer', default: 0, description: :'configuration.descriptions.audits_retention_months' },
    'panel_popout' => { category: 'boolean', default: true, description: :'configuration.descriptions.panel_popout' },
    'serialization_chunk_limit' => { category: 'integer', default: 128, description: :'configuration.descriptions.serialization_chunk_limit' },
    'serialization_encryption_key' => { category: 'string', default: '', description: :'configuration.descriptions.serialization_encryption_key' },
    'session_expiry' => { category: 'integer', default: 720, description: :'configuration.descriptions.session_expiry' },
    'session_lockout_attempts' => { category: 'integer', default: 10, description: :'configuration.descriptions.session_lockout_attempts' },
    'session_lockout_expiry' => { category: 'integer', default: 5, description: :'configuration.descriptions.session_lockout_expiry' },
    'session_mfa_required' => { category: 'integer', default: 0, description: :'configuration.descriptions.session_mfa_required' },
    'session_password_complexity' => { category: 'integer', default: 1, description: :'configuration.descriptions.session_password_complexity' },
    'session_password_minimum_length' => { category: 'integer', default: 8, description: :'configuration.descriptions.session_password_minimum_length' },
    'session_reset_password_enabled' => { category: 'boolean', default: true, description: :'configuration.descriptions.session_reset_password_enabled' },
    'session_reset_password_expiry' => { category: 'integer', default: 10, description: :'configuration.descriptions.session_reset_password_expiry' },
    'session_timeout' => { category: 'integer', default: 120, description: :'configuration.descriptions.session_timeout' },
    'session_trusted_device_days' => { category: 'integer', default: 0, description: :'configuration.descriptions.session_trusted_device_days' },
    'site_theme' => { category: 'string', default: 'blue', description: :'configuration.descriptions.site_theme' },
    'site_title' => { category: 'string', default: '', description: :'configuration.descriptions.site_title' },
    'site_icon' => { category: 'string', default: '', description: :'configuration.descriptions.site_icon' },
    'site_logo' => { category: 'string', default: '', description: :'configuration.descriptions.site_logo' },
    'site_host' => { category: 'string', default: '', description: :'configuration.descriptions.site_host' }, # before site_email, which uses it
    'site_email' => { category: 'string', default: '', description: :'configuration.descriptions.site_email' }
  }.freeze
  DESCRIPTIONS = SETTINGS.transform_values { |s| s[:description].to_s }.freeze

  # The gem's own settings are site admins' only, to read and to change
  # (whoever else may read Configurations doesn't get these rows, their
  # audit trail, notes, deleted history or exports): among them the key
  # exports are encrypted with, which decrypts them on any site that has it.
  # An app's own settings follow the permissions.
  ADMIN_ONLY_SETTINGS = SETTINGS.keys.freeze

  # A setting's description as people read it: a translation key
  # (configuration.descriptions.<name>, what the gem stores for its own
  # settings) in the current language; none: the translation of the
  # setting's own key when there is one (an app's settings: its locale
  # files); else the text someone wrote
  def self.describe(text, name = nil)
    if text.blank?
      key = "configuration.descriptions.#{name}"
      return name.present? && I18n.exists?(key) ? I18n.t(key) : text
    end
    return text unless text.is_a?(String) && text.match?(/\Aconfiguration\.descriptions\.\w+\z/)
    I18n.t(text, default: text)
  end

  # Creates the gem's settings that are missing, and describes those without
  # a description. Values someone set stay. Once per process (force: again).
  def self.seed!(force: false)
    return if @seeded && !force
    return unless VueScaffold::Configuration.table_exists? && VueScaffold::Configuration.column_names.include?('category')
    @seeded = true
    existing = VueScaffold::Configuration.unscoped.where(name: SETTINGS.keys).pluck(:name, :description).to_h
    VueScaffold.trusted_write { VueScaffold::Audit.disable do
      SETTINGS.each do |name, setting|
        key = setting[:description].to_s
        if !existing.key?(name)
          VueScaffold::Configuration.create!(name: name, category: setting[:category], value: setting[:default].to_s, description: key)
        elsif existing[name].blank? || existing[name] == I18n.t(key, locale: :en, default: nil)
          # none, or the English text stored before descriptions were translated
          VueScaffold::Configuration.unscoped.where(name: name).update_all(description: key)
        end
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
        next # created meanwhile by another process
      end
    end }
    VueScaffold::Serialization.ensure_encryption_key! # exports are always encrypted: a key from the start
    VueScaffold::Group.ensure_anonymous! # the built-in group visitors are judged by
  rescue ActiveRecord::ActiveRecordError => e
    VueScaffold.debug("configuration seed failed: #{e.message}")
  end

  # Settings the browser uses, with their defaults: sent with the page
  # (vs-settings meta tag) and pushed to open pages when they change. Only
  # these leave the server.
  CLIENT_SETTINGS = { 'panel_popout' => true, 'session_reset_password_enabled' => true, 'site_theme' => 'blue', 'site_title' => '', 'site_icon' => '', 'site_logo' => '' }.freeze

  def self.client_settings
    { 'panel_popout' => VueScaffold::Configuration.boolean('panel_popout', true),
      'session_reset_password_enabled' => VueScaffold::Security.reset_password_enabled?,
      'site_theme' => VueScaffold.site_theme,
      'site_title' => VueScaffold.site_title,
      'site_icon' => VueScaffold.site_icon.to_s,
      'site_logo' => VueScaffold.site_logo.to_s }
  end
  TRUE_VALUES = %w[1 on t true yes].freeze
  FALSE_VALUES = [ '', '0', 'off', 'f', 'false', 'no' ].freeze

  # The category a default value suggests, for a setting created on first read.
  def self.category_for(value)
    case value
    when true, false then 'boolean'
    when Integer then 'integer'
    when Float, BigDecimal then 'float'
    when Hash, Array then 'json'
    else 'string'
    end
  end

  # The value in its standard form for the category, or raises ArgumentError.
  def self.normalize(category, value)
    text = value.to_s.strip
    case category
    when 'boolean'
      return 'true' if TRUE_VALUES.include?(text.downcase)
      return 'false' if FALSE_VALUES.include?(text.downcase)
      raise ArgumentError
    when 'integer' then Integer(text, 10).to_s
    when 'float' then Float(text).to_s
    when 'json' then JSON.pretty_generate(JSON.parse(text))
    else text
    end
  rescue JSON::ParserError, TypeError
    raise ArgumentError
  end

  # The value as a Ruby value of the category.
  def self.cast(category, value)
    case category
    when 'boolean' then TRUE_VALUES.include?(value.to_s.strip.downcase)
    when 'integer' then Integer(value.to_s.strip, 10)
    when 'float' then Float(value.to_s.strip)
    when 'json' then JSON.parse(value.to_s)
    else value.to_s
    end
  end
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    validates :name, presence: true, uniqueness: true
    validates :category, inclusion: { in: CATEGORIES }
    validate :value_fits_category
    # the chunk limit (MB): one at least
    validate { errors.add(:value, :greater_than_or_equal_to, count: 1) if name == 'serialization_chunk_limit' && value.to_s.strip.to_i < 1 }
    # 0: the whole trail kept; otherwise never below the app's floor
    validate do
      next unless name == 'audits_retention_months' && !@value_invalid
      months = value.to_s.strip.to_i
      minimum = VueScaffold.config.audits_minimum_retention_months.to_i
      errors.add(:value, I18n.t('configuration.errors.retention_minimum', minimum: minimum)) if months.negative? || (months.positive? && months < minimum)
    end
    # the site icon and logo: a path on this site or an http(s) address
    validate do
      errors.add(:value, I18n.t('configuration.errors.icon_url')) if %w[site_icon site_logo].include?(name) && !VueScaffold.icon_url?(value.to_s.strip)
    end
    # the export key: at least 32 characters once set (an empty one is made at startup)
    validate(on: :update) do
      if name == VueScaffold::Serialization::KEY_SETTING && value.to_s.strip.length < VueScaffold::Serialization::MINIMUM_KEY_LENGTH
        errors.add(:value, I18n.t('serialization.key_too_short', setting: name, length: VueScaffold::Serialization::MINIMUM_KEY_LENGTH))
      end
    end

    before_validation :normalize_value
    before_validation :keep_description_key
    # the gem's own settings stay: never deleted (site admins either) nor renamed
    before_destroy :keep_built_in, prepend: true
    validate(on: :update) { errors.add(:name, I18n.t('configuration.errors.built_in')) if will_save_change_to_name? && SETTINGS.key?(name_in_database) }

    before_save :apply_configuration

    after_commit :commit_cache
    after_commit :push_client_setting

  end

  class_methods do
    # Applied from another node (replication, §9.8): the cached value, and open
    # pages' client settings, as a local save would (its after_commit).
    def vs_on_replicated(changes)
      where(id: Array(changes[:created]) + Array(changes[:updated])).each do |setting|
        setting.send(:commit_cache)        # (private: the after_commit callbacks)
        setting.send(:push_client_setting)
      end
    end

    # The value (a string). A setting read for the first time is created
    # with the default, in the category given or the default suggests.
    def [](name, default = nil, category = nil)
      Rails.cache.fetch("configurations/#{name}") do
        config = VueScaffold::Configuration.unscoped.find_by(name: name)
        unless config
          category ||= VueScaffold::Models::Configuration.category_for(default)
          value = category == 'json' && !default.is_a?(String) ? default.to_json : default
          VueScaffold.trusted_write { VueScaffold::Audit.disable { config = VueScaffold::Configuration.create!(name: name, value: value, category: category, description: DESCRIPTIONS[name.to_s]) } }
        end
        config.value
      end
    end

    def boolean(name, default = false)
      VueScaffold::Models::Configuration::TRUE_VALUES.include?(self[name, default.to_s, 'boolean'].to_s.strip.downcase)
    end

    def int(name, default = 0)
      Integer(self[name, default, 'integer'].to_s.strip, 10) rescue default
    end

    def float(name, default = 0.0)
      Float(self[name, default, 'float'].to_s.strip) rescue default
    end

    def json(name, default = {})
      JSON.parse(self[name, default.to_json, 'json'].to_s) rescue default
    end

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.respond_to?(:authorized_query) ? self.authorized_query(user) : self.unscoped # (visitors too: their rules, never every record)
      query = query.reorder(:name)
      query = query.where('name ILIKE ?', "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, :name)
    end

    # as the permissions allow, without the gem's settings (site admins only)
    def authorized_query(user, permission = 'read', options = {})
      query = super
      return query if VueScaffold.admin_user?(user) || VueScaffold.denied_query?(query)
      query.where.not(name: VueScaffold::Models::Configuration::ADMIN_ONLY_SETTINGS)
    end

    # deleted settings: the same (the recycle bin, the trail of deleted rows)
    def recycle_scope(user, audits, permission = 'recycle')
      audits = super
      return audits if VueScaffold.admin_user?(user) || VueScaffold.denied_query?(audits)
      audits.where("COALESCE(audits.data -> 'attributes' ->> 'name', '') NOT IN (?)", VueScaffold::Models::Configuration::ADMIN_ONLY_SETTINGS)
    end

    def clear_cache_authorized_for?(user, record = nil, options = {})
      user.try(:admin)
    end

    def vs_config
      {
        menu: [
          { name: 'maintenance.system', parent: 'maintenance', i18n: 'menu.system', label: 'System', icon: 'fa-cogs', order: 400 },
          { name: 'maintenance.system.configurations', parent: 'maintenance.system', i18n: 'activerecord.models.configuration,2', label: 'Configurations', icon: 'fa-cog', order: 100 },
          { name: 'maintenance.system.configurations.clear_cache', parent: 'maintenance.system.configurations', action: 'clear_cache', i18n: 'menu.clear_cache', label: 'Clear Cache', icon: 'fa-broom', order: 100, history: false }
        ],
        actions: { clear_cache: { menu: false } }, # (from the System menu)
        create: {
          columns: [ :name, :description, :category, :value ]
        },
        update: {
          columns: [ :name, :description, :category, :value ]
        },
        list: {
          columns: [ :name, :category, :description, :value ]
        },
        show: {
          columns: [ :id, :name, :description, :category, :value ]
        },
        sorting: { name: :asc },
        columns: {
          name: { css_class: 'vs-tight' },
          category: { css_class: 'vs-tight', form_ui: :select, search_ui: :select,
                      options: { select: CATEGORIES.to_h { |c| [ c, :"configuration.categories.#{c}" ] }, dependencies: [ :value ] } },
          value: { form_ui: :text },
          description: { search_sql: description_search_sql, sort_sql: description_shown_sql } # (searched and sorted as shown: in this language)
        }
      }
    end

    # The Description column as people read it (describe: a translation key
    # in this language), else as stored
    def description_shown_sql
      shown = (VueScaffold::Configuration.unscoped.pluck(:name, :description) rescue []).filter_map do |name, text|
        described = VueScaffold::Models::Configuration.describe(text, name)
        described.present? && described != text ? "WHEN #{VueScaffold.sql_text(name, connection)} THEN #{VueScaffold.sql_text(described, connection)}" : nil
      end
      shown.empty? ? 'configurations.description' : "(CASE configurations.name #{shown.join(' ')} ELSE configurations.description END)"
    end

    # searched as read, or as stored
    def description_search_sql = "concat_ws(' ', configurations.description, #{description_shown_sql})"
  end

  def to_label
    self.name
  end

  # One of the gem's own settings (SETTINGS): required, so never deleted
  # (by site admins either) nor renamed; read and changed by site admins
  # only (authorized_query).
  def built_in? = SETTINGS.key?(name_in_database.to_s)

  # no delete offered for them, to anyone
  def authorized_for?(user, permission = 'read', options = {})
    return false if built_in? && %w[delete recycle expunge].include?(permission.to_s)
    super
  end

  # their name stays (renamed, the setting would be gone)
  def authorized_column_for?(user, permission = 'read', col)
    return false if built_in? && permission.to_s == 'update' && col.to_s == 'name'
    super
  end

  # (a delete without callbacks: refused the same)
  def delete
    return super unless built_in?
    errors.add(:name, I18n.t('configuration.errors.built_in'))
    false
  end

  # The value as a Ruby value of its category (true, 42, 1.5, a Hash, ...).
  def typed_value
    VueScaffold::Models::Configuration.cast(category, value)
  end

  # Form input for the value, from the category (the form is drawn again
  # when the category changes): a checkbox, a number, or text.
  module ScaffoldColumns
    # The description in the current language (the gem's settings store a
    # translation key), in the list, Properties and the form
    def configuration_description_column(record, config)
      { style: nil, value: VueScaffold::Models::Configuration.describe(record.description, record.name) }
    end

    def configuration_description_show_column(record, config)
      VueScaffold::Models::Configuration.describe(record.description, record.name)
    end

    def configuration_description_form_column(record, config)
      { 'ui' => (config['form_ui'] || config['ui'] || 'string').to_s, 'value' => VueScaffold::Models::Configuration.describe(record&.description, record&.name),
        'options' => config['options'] || {} }
    end

    def configuration_value_form_column(record, config)
      value = record&.value
      case record&.category
      when 'boolean'
        { 'ui' => 'checkbox', 'value' => VueScaffold::Models::Configuration::TRUE_VALUES.include?(value.to_s.strip.downcase), 'options' => { 'required' => false } }
      when 'integer'
        { 'ui' => 'integer', 'value' => (Integer(value.to_s.strip, 10) rescue nil) }
      when 'float'
        { 'ui' => 'decimal', 'value' => (Float(value.to_s.strip) rescue nil) }
      else
        { 'ui' => 'text', 'value' => value }
      end
    end
  end

  private

  def keep_built_in
    return unless built_in?
    errors.add(:name, I18n.t('configuration.errors.built_in'))
    throw :abort
  end

  # The form shows a translated description: saved unchanged, it stays the
  # translation key (still translated for everyone); changed, the new text
  def keep_description_key
    return unless will_save_change_to_description?
    was = description_in_database
    shown = VueScaffold::Models::Configuration.describe(was, name)
    return if shown.blank? || was.to_s == shown.to_s # (someone's own text: nothing was translated)
    self.description = was if description.to_s == shown.to_s
  end

  def normalize_value
    self.category = 'string' if category.blank?
    self.value = VueScaffold::Models::Configuration.normalize(category, value) if CATEGORIES.include?(category)
  rescue ArgumentError
    @value_invalid = true
  end

  def value_fits_category
    errors.add(:value, I18n.t('configuration.errors.invalid_value', category: I18n.t("configuration.categories.#{category}", default: category.to_s).downcase)) if @value_invalid
    @value_invalid = false
  end

  def apply_configuration
    self.value ||= ''
    self.value = self.value.strip
    if self.name == 'site_host'
      self.value = `hostname -f`.strip if value.to_s.length == 0
      Rails.application.config.action_mailer.default_url_options = { host: self.value }
    elsif self.name == 'site_email'
      self.value = "webmaster@#{VueScaffold::Configuration['site_host']}" if value.to_s.length == 0
    elsif self.name == 'session_lockout_attempts'
      self.value = 10 if self.value.to_i > 10
      self.value = 3 if self.value.to_i < 3
    elsif self.name == 'session_lockout_expiry'
      self.value = 120 if self.value.to_i > 120
      self.value = 1 if self.value.to_i < 1
    elsif self.name == 'session_password_minimum_length'
      self.value = 72 if self.value.to_i > 72
      self.value = 5 if self.value.to_i < 5
    elsif %w[session_password_complexity session_mfa_required].include?(self.name)
      self.value = self.value.to_i.clamp(0, 3)
    elsif self.name == 'session_reset_password_expiry'
      self.value = 120 if self.value.to_i > 120
      self.value = 5 if self.value.to_i < 5
    elsif self.name == 'session_timeout'
      self.value = 480 if self.value.to_i > 480
      self.value = 5 if self.value.to_i < 5
    elsif self.name == 'session_expiry'
      self.value = 1440 if self.value.to_i > 1440
      self.value = 60 if self.value.to_i < 60
    end
  end

  # A setting the browser uses changed: open pages get the new value.
  def push_client_setting
    names = [ name, name_before_last_save ].compact.uniq & CLIENT_SETTINGS.keys
    return if names.empty?
    settings = names.to_h do |n|
      value = persisted? && n == name ? typed_value : CLIENT_SETTINGS[n] # deleted or renamed: the default
      value = value.presence || VueScaffold.default_site_title if n == 'site_title' # (empty: the app's name)
      [ n, value ]
    end
    VueScaffold::Live.settings_changed(settings)
  end

  def commit_cache
    if self.persisted?
      Rails.cache.write("configurations/#{self.name}", self.value)
    else
      Rails.cache.delete("configurations/#{self.name}")
    end
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    def action_clear_cache
      Rails.cache.clear
      VueScaffold.config.cache.clear
      VueScaffold::Model.clear_configs
      @json['_reload_'] = true
      respond(@json, :ok)
    end
  end
end
