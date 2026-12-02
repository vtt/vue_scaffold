require 'ipaddr'
# dependencies (an app's Gemfile need not list them)
require 'activerecord-import'
require 'activerecord/session_store'
require 'jwt'
require 'rotp'
require 'vite_rails'
require 'vue_scaffold/version'
require 'vue_scaffold/config'
require 'vue_scaffold/engine'

module VueScaffold
  # PostgreSQL schema holding the platform's tables.
  SCHEMA = 'admin'

  # Changes a user's authorization cache key (SQL SET fragment). A counter, so
  # every change is seen, even several within one second.
  AUTHORIZATION_CACHE_BUMP = 'authorization_cache_key = COALESCE(authorization_cache_key, 0) + 1'.freeze

  # The gem's models by their plain names (VueScaffold::<name>; before they
  # were namespaced, data stored them plainly: see namespace_stored_types!)
  PLATFORM_MODELS = %w[User Group Membership Permission Session Audit Comment Configuration Language Translation Menu Help].freeze

  # Models with their own authorized_query rules instead of Permission records.
  NON_PERMISSIBLES = %w[User Group Membership Permission Session Audit Comment].map { |name| "VueScaffold::#{name}" }.freeze

  # Core classes load on first use (after the host app has booted).
  autoload :Model, 'vue_scaffold/model'
  autoload :AuditPartitions, 'vue_scaffold/audit_partitions'
  autoload :Handler, 'vue_scaffold/handler'
  autoload :Columns, 'vue_scaffold/columns'
  autoload :Controller, 'vue_scaffold/controller'
  autoload :Authorizable, 'vue_scaffold/authorizable'
  autoload :Auditable, 'vue_scaffold/auditable'
  autoload :Commentable, 'vue_scaffold/commentable'
  autoload :Serializable, 'vue_scaffold/serializable'
  autoload :Serialization, 'vue_scaffold/serialization'
  autoload :Models, 'vue_scaffold/models'
  autoload :AdminTable, 'vue_scaffold/admin_table'
  autoload :Dashboard, 'vue_scaffold/dashboard'
  autoload :Menus, 'vue_scaffold/menus'
  autoload :Paths, 'vue_scaffold/paths'
  autoload :Delegation, 'vue_scaffold/delegation'
  autoload :OriginCheck, 'vue_scaffold/origin_check'
  autoload :Security, 'vue_scaffold/security'
  autoload :SSO, 'vue_scaffold/sso'
  autoload :RequestContext, 'vue_scaffold/request_context'
  autoload :Authentication, 'vue_scaffold/authentication'
  autoload :Routes, 'vue_scaffold/routes'
  autoload :Translations, 'vue_scaffold/translations'
  autoload :ClientPayload, 'vue_scaffold/client_payload'
  autoload :Cable, 'vue_scaffold/cable'
  autoload :Connection, 'vue_scaffold/connection'
  autoload :Live, 'vue_scaffold/live'

  class << self
    def config = (@config ||= Config.new)
    def configure = yield(config)

    # True when an authorization query grants nothing (built from .none).
    # null_relation? is internal Rails API; the host's test suite pins it.
    def denied_query?(relation)
      relation.nil? || relation.null_relation?
    end

    def cache_fetch(*keys, &block) = config.cache.fetch(*keys, &block)

    # A public model (scaffold :public): every session, signed in or not, has
    # full access to it, its audit trail, recycle bin and comments. Every
    # other scaffolded model uses authorization (VueScaffold::Authorizable).
    def public_model?(model) = model.is_a?(Class) && model.respond_to?(:vs_public?) && model.vs_public?

    # A scaffolded model that is not public and has no rules at all: site
    # admins only (Model.vs_unruled?).
    def unruled_model?(model) = model.is_a?(Class) && model.respond_to?(:vs_unruled?) && model.vs_scaffolded? && model.vs_unruled?

    # A signed-in, enabled site admin (the user an admin simulates counts as that user).
    def admin_user?(user)
      user.is_a?(VueScaffold::User) && user.enabled && (user.simulated_user || user).admin?
    end

    # Freezes nested Hashes, Arrays and Strings (other objects as they are).
    def deep_freeze(value)
      case value
      when Hash then value.each_value { |v| deep_freeze(v) }
      when Array then value.each { |v| deep_freeze(v) }
      when String then nil
      else return value
      end
      value.freeze
    end

    # Per-request memo (cleared by the host around each request).
    def request_cache(*keys)
      store = Thread.current[:request_cache]
      return yield unless store
      store.key?(keys) ? store[keys] : (store[keys] = yield)
    end

    # The site's color theme: the site_theme setting when it names one of
    # config.themes, else the first of them (blue).
    def site_theme
      name = VueScaffold::Configuration['site_theme', config.themes.first].to_s
      config.themes.include?(name) ? name : config.themes.first
    end

    # A user's own color theme (their preference, when still offered), or nil.
    def user_theme(user)
      name = user.try(:data).try(:dig, 'preferences', 'theme').to_s
      config.themes.include?(name) ? name : nil
    end

    # The theme a page shows: the user's own, else the site's.
    def theme_for(user) = user_theme(user) || site_theme

    # A stored type naming a gem model plainly ("User", or a menu link
    # "Configuration#clear_cache"), with its namespace; others as they are.
    def namespaced_type(name)
      base, action = name.to_s.split('#', 2)
      return name unless PLATFORM_MODELS.include?(base)
      [ "VueScaffold::#{base}", action ].compact.join('#')
    end

    # Existing data from before the gem's models were namespaced: renames the
    # plain names stored in type columns (audits, permissions, comments, the
    # rows kept in deleted records' audit entries) and menu links. Run once,
    # from a data migration. Returns { 'table.column' => rows changed }.
    def namespace_stored_types!
      connection = ActiveRecord::Base.connection
      names = PLATFORM_MODELS.map { |n| connection.quote(n) }.join(', ')
      prefix = connection.quote('VueScaffold::')
      table = ->(name) { connection.quote_table_name("#{SCHEMA}.#{name}") }
      counts = {}
      { 'audits' => 'item_type', 'permissions' => 'item_type', 'comments' => 'commentable_type' }.each do |name, column|
        counts["#{name}.#{column}"] = connection.update("UPDATE #{table.(name)} SET #{column} = #{prefix} || #{column} WHERE #{column} IN (#{names})")
      end
      counts['menus.link'] = connection.update("UPDATE #{table.('menus')} SET link = #{prefix} || link WHERE split_part(link, '#', 1) IN (#{names})")
      # deleted records' rows, as the recycle bin re-inserts them
      { 'Permission' => 'item_type', 'Comment' => 'commentable_type' }.each do |model, column|
        counts["audits.data.#{column}"] = connection.update(<<~SQL)
          UPDATE #{table.('audits')} SET data = jsonb_set(data, '{attributes,#{column}}', to_jsonb(#{prefix} || (data -> 'attributes' ->> '#{column}')))
          WHERE item_type = 'VueScaffold::#{model}' AND (data -> 'attributes' ->> '#{column}') IN (#{names})
        SQL
      end
      counts
    end

    # A model class its name leads back to (a constant): not a class built at
    # runtime, which can't be addressed by name or marshaled into a cache.
    def named_model?(model) = model.name.present? && model.name.safe_constantize.equal?(model)

    # A model's name for people, singular or plural by count. Rails only
    # pluralizes when the app translates the name (activerecord.models.x.one
    # / .other); without that it says "project" for any count. Here the
    # plural falls back to the pluralized name ("projects"), in the current
    # locale's inflections (none defined: unchanged).
    # Both lookups pass their fallback text, so a missing name is recorded
    # (VueScaffold::Translations) with one/other values to correct, not blank.
    def human_model_name(model, count: 1)
      name = model.model_name
      singular = name.human(default: name.element.humanize) # Rails' own fallback, given explicitly
      return singular if count == 1
      name.human(count: count, default: singular.pluralize(I18n.locale))
    end

    # Where an IP address is ("City, Region (CC)"), from the app's
    # config.ip2location lookup; nil without one, for loopback or invalid
    # addresses, and when the lookup fails (logged: a broken database file
    # must not stop an audit, a sign-in or an email).
    def ip_location(ip)
      lookup = config.ip2location
      address = displayable_ip(ip)
      return nil unless lookup && address
      lookup.call(address).presence
    rescue StandardError => e
      config.logger&.warn("vue_scaffold: config.ip2location failed for #{address}: #{e.class}: #{e.message}")
      nil
    end

    # An IP address worth showing: valid and not loopback (::1, 127.0.0.1 say
    # nothing about where a user is); IPv4-mapped IPv6 shown as IPv4. nil otherwise.
    def displayable_ip(ip)
      address = IPAddr.new(ip.to_s.strip) rescue nil
      return nil if address.nil? || ip.to_s.include?('/')
      address = address.native
      address.loopback? ? nil : address.to_s
    end
    def debug(message) = config.logger&.debug(message)
  end
end
