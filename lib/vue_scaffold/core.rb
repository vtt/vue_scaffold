# The gem's core: its schema, its configuration (VueScaffold.configure) and
# the classes that load on first use. Required by both entry points:
# vue_scaffold (the whole platform, the Engine) and vue_scaffold/replication_only
# (the replication alone, a Railtie).
require 'ipaddr'

module VueScaffold
  # PostgreSQL schema holding the platform's tables.
  SCHEMA = 'admin'

  # Changes a user's authorization cache key (SQL SET fragment). A counter, so
  # every change is seen, even several within one second.
  AUTHORIZATION_CACHE_BUMP = 'authorization_cache_key = COALESCE(authorization_cache_key, 0) + 1'.freeze

  # Models with their own authorized_query rules instead of Permission records.
  NON_PERMISSIBLES = %w[User Identity TrustedDevice Passkey Group Membership Permission Session Audit Comment].map { |name| "VueScaffold::#{name}" }.freeze

  # Core classes load on first use (after the host app has booted).
  autoload :Model, 'vue_scaffold/model'
  autoload :RoleScope, 'vue_scaffold/role_scope'
  autoload :Visibility, 'vue_scaffold/visibility'
  autoload :AuditPartitions, 'vue_scaffold/audit_partitions'
  autoload :Handler, 'vue_scaffold/handler'
  autoload :Columns, 'vue_scaffold/columns'
  autoload :Attachments, 'vue_scaffold/attachments'
  autoload :Controller, 'vue_scaffold/controller'
  autoload :ApiAuthentication, 'vue_scaffold/api_authentication'
  autoload :Authorizable, 'vue_scaffold/authorizable'
  autoload :WriteGuard, 'vue_scaffold/write_guard'
  autoload :SafeHtml, 'vue_scaffold/safe_html'
  autoload :Anonymous, 'vue_scaffold/anonymous'
  autoload :Auditable, 'vue_scaffold/auditable'
  autoload :UserAgent, 'vue_scaffold/user_agent'
  autoload :Passkeys, 'vue_scaffold/passkeys'
  autoload :Commentable, 'vue_scaffold/commentable'
  autoload :Serializable, 'vue_scaffold/serializable'
  autoload :Serialization, 'vue_scaffold/serialization'
  autoload :CsvReader, 'vue_scaffold/csv_reader'
  autoload :Alerts, 'vue_scaffold/alerts'
  autoload :Models, 'vue_scaffold/models'
  autoload :AdminTable, 'vue_scaffold/admin_table'
  autoload :Dashboard, 'vue_scaffold/dashboard'
  autoload :Menus, 'vue_scaffold/menus'
  autoload :ListSearch, 'vue_scaffold/list_search'
  autoload :Helps, 'vue_scaffold/helps'
  autoload :Paths, 'vue_scaffold/paths'
  autoload :Delegation, 'vue_scaffold/delegation'
  autoload :OriginCheck, 'vue_scaffold/origin_check'
  autoload :Security, 'vue_scaffold/security'
  autoload :SSO, 'vue_scaffold/sso'
  autoload :RequestContext, 'vue_scaffold/request_context'
  autoload :Authenticator, 'vue_scaffold/authenticator'
  autoload :Authentication, 'vue_scaffold/authentication'
  autoload :Routes, 'vue_scaffold/routes'
  autoload :Translations, 'vue_scaffold/translations'
  autoload :ClientPayload, 'vue_scaffold/client_payload'
  autoload :Cable, 'vue_scaffold/cable'
  autoload :Connection, 'vue_scaffold/connection'
  autoload :Live, 'vue_scaffold/live'
  autoload :Replication, 'vue_scaffold/replication'

  # A model's vs_config that can't be read (VueScaffold::Model.check_configs!): the app won't start.
  class ConfigError < StandardError; end

  # A write the signed-in user may not make (VueScaffold::WriteGuard).
  class WriteRefused < StandardError
    attr_reader :record, :permission

    def initialize(record, permission)
      @record = record
      @permission = permission
      super("#{permission} refused: #{record.class.name} #{record.id_in_database || '(new)'}")
    end
  end

  class << self
    def config = (@config ||= Config.new)

    # The replication alone (require: 'vue_scaffold/replication_only'): no
    # admin platform, its tables, models, pages or settings.
    def replication_only? = @replication_only == true

    def replication_only!
      raise LoadError, 'vue_scaffold: the whole platform is loaded already (vue_scaffold); require one of the two' if defined?(VueScaffold::Engine)
      @replication_only = true
    end

    # Runs writes the platform makes on its own behalf during a request (the
    # audit trail, sessions, sign-in counters, preferences) without the
    # signed-in user's write checks (VueScaffold::WriteGuard). Host code uses
    # it the same way, for writes of its own that no user makes, and for
    # grants an action gives after checking the user itself: past the
    # delegation cap too (VueScaffold::Delegation.capped_operator?).
    def trusted_write
      previous = Thread.current[:vs_trusted_write]
      Thread.current[:vs_trusted_write] = true
      yield
    ensure
      Thread.current[:vs_trusted_write] = previous
    end
    def configure
      yield(config)
      apply_aliases! if @code_ready
    end

    # Points config.aliases' names (and config.alias_user's) at the gem's
    # models: { 'User' => :user, 'Group' => 'VueScaffold::Group' }. Called by
    # the engine's to_prepare, once the gem's models can load (not while
    # initializers run) and after each reload, which makes new classes; then
    # by every configure after that.
    def apply_aliases!
      @code_ready = true
      wanted = {}
      wanted[config.alias_user.to_s] = 'VueScaffold::User' if config.alias_user.present?
      (config.aliases || {}).each do |name, model|
        target = model_for_alias(name, model)
        raise ArgumentError, "config.aliases: #{name} is also config.alias_user (#{wanted[name.to_s]})" if wanted[name.to_s] && wanted[name.to_s] != target
        wanted[name.to_s] = target
      end
      wanted.each { |name, target| define_alias(name, target) }
    end
    alias apply_user_alias! apply_aliases! # (its older name)

    # a model of the gem's by its name: :group, 'Group' or 'VueScaffold::Group'
    def model_for_alias(name, model)
      target = model.to_s.start_with?('VueScaffold::') ? model.to_s : "VueScaffold::#{model.to_s.camelize}"
      klass = target.safe_constantize
      valid = klass.is_a?(Class) && klass < VueScaffold::ApplicationRecord && !klass.abstract_class?
      raise ArgumentError, "config.aliases: #{name} => #{model.inspect} is not one of the gem's models (VueScaffold::Group, :group...)" unless valid
      klass.name
    end

    def define_alias(name, target)
      label = target == 'VueScaffold::User' && name == config.alias_user.to_s ? 'config.alias_user' : 'config.aliases'
      raise ArgumentError, "#{label} must be a top-level constant name, not #{name.inspect}" unless name.match?(/\A[A-Z]\w*\z/)
      model = target.constantize
      if Object.const_defined?(name, false)
        current = Object.const_get(name, false)
        return if current.equal?(model)
        unless current.is_a?(Class) && current.name == target # the class before a reload
          raise ArgumentError, "#{label}: #{name} is already defined by the app (#{current.inspect}); remove it or choose another name"
        end
        Object.send(:remove_const, name)
      end
      Object.const_set(name, model)
    end

    # True when an authorization query grants nothing (built from .none).
    # null_relation? is internal Rails API; the host's test suite pins it.
    def denied_query?(relation)
      relation.nil? || relation.null_relation?
    end

    def cache_fetch(*keys, &block) = config.cache.fetch(*keys, &block)

    # A scaffolded model that is not public and has no rules at all: site
    # admins only (Model.vs_unruled?).
    def unruled_model?(model) = model.is_a?(Class) && model.respond_to?(:vs_unruled?) && model.vs_scaffolded? && model.vs_unruled?

    # A signed-in, enabled site admin (the user an admin simulates counts as that user).
    # The permission commenting on a model's records asks: 'comment', except
    # for the gem's own models that take no permission records
    # (NON_PERMISSIBLES: users, groups, ...), where whoever may update a
    # record may comment on it. (Comments themselves: replies follow the
    # record at the top of the thread.)
    def comment_permission(model)
      name = model.try(:name).to_s
      name != 'VueScaffold::Comment' && NON_PERMISSIBLES.include?(name) ? 'update' : 'comment'
    end

    def admin_user?(user)
      user.is_a?(VueScaffold::User) && user.enabled && (user.simulated_user || user).admin?
    end

    # Visitors' identity to the rules (nobody signed in): VueScaffold::Anonymous.
    def anonymous = (@anonymous ||= VueScaffold::Anonymous.new)

    # Who the rules judge: the user, or for a visitor (nil) the anonymous identity.
    def principal(user) = user.nil? ? anonymous : user

    # Whether the rules can judge it: a user, or the anonymous identity.
    def principal?(user) = user.is_a?(VueScaffold::User) || user.is_a?(VueScaffold::Anonymous) || user.is_a?(VueScaffold::RoleScope) # (RoleScope: what a menu shows, never an action)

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

    # Whether `user` keeps preferences (theme, language, list layouts) in its
    # record: signed-in users but immutable ones (service accounts, which
    # have no preferences: what they choose lasts for the session).
    def preferences_user?(user) = user.is_a?(VueScaffold::User) && !user.immutable

    # A user's own choice of `name` ('theme', 'locale'): from their
    # preferences, an immutable user's from the session.
    def user_choice(user, name, session = nil)
      return user.data.to_h.dig('preferences', name).to_s if preferences_user?(user)
      user.is_a?(VueScaffold::User) && session ? session["vs_#{name}"].to_s : ''
    end

    # Keeps a user's own choice of `name` ('theme', 'locale'; empty: none) in
    # their preferences; an immutable user has none: in the session, for as
    # long as it lasts. The host app's own pages may set them too (a language
    # picker of their own); the value is the caller's to check.
    def keep_user_choice(user, name, value, session = nil)
      value = value.to_s
      if preferences_user?(user)
        # (as the row is now: a copy loaded earlier has an older lock_version,
        # and update_columns on it would change nothing, silently)
        row = user.class.unscoped.find(user.id)
        data = (row.data || {}).deep_dup
        preferences = (data['preferences'] ||= {})
        value.empty? ? preferences.delete(name) : preferences[name] = value
        VueScaffold.trusted_write { row.update_columns(data: data) } # (the platform's)
        user.data = data
        user.clear_attribute_changes([ :data ])
      elsif session
        session["vs_#{name}"] = value.presence
      end
    end

    # A user's own color theme (their preference, when still offered), or nil.
    def user_theme(user, session = nil)
      name = user_choice(user, 'theme', session)
      config.themes.include?(name) ? name : nil
    end

    # The site's title (the site_title setting; empty: the app's name, e.g.
    # Masterhub): the Vue client's browser tab, the sign-in pages, and the
    # security emails' sender name and subjects.
    # Replication alone: the app's name (no settings table).
    def site_title = (VueScaffold::Configuration['site_title'].presence unless replication_only?) || default_site_title

    # The address the site's notifications come from (security notices,
    # alerts): noreply@ the site_host, which no one reads (a reply is refused).
    # The site_host's domain needs SPF (and DKIM) for them to be trusted.
    # Replication alone (no settings table): the host of the app's mailer
    # links (config.action_mailer.default_url_options).
    def noreply_email = "noreply@#{site_host.presence || 'localhost'}"

    def site_host
      return VueScaffold::Configuration['site_host'].to_s.strip unless replication_only?
      defined?(ActionMailer::Base) ? ActionMailer::Base.default_url_options[:host].to_s.strip : ''
    end

    # The site admin's address (site_email): a person's, where replies to the
    # notifications go (their Reply-To); nil when not set
    def site_admin_email = VueScaffold::Configuration['site_email'].to_s.strip.presence

    # The name an authenticator app files the site's one-time passwords
    # under: the site's title, with its environment outside production
    # ("Postgrid (staging)"), so a staging account never looks like the real one
    def otp_issuer
      env = defined?(Rails) ? Rails.env.to_s : 'production'
      env == 'production' ? site_title : "#{site_title} (#{env})"
    end

    # The site's icon: the site_icon setting, else config.favicon; nil: none
    def site_icon = site_image('site_icon', config.favicon)

    # The site's logo: the site_logo setting, else config.logo; nil: none
    def site_logo = site_image('site_logo', config.logo)

    # a setting's image address, else the code's default (each only when valid)
    def site_image(setting, default)
      [ VueScaffold::Configuration[setting].to_s.strip, default.to_s.strip ].find { |url| url.present? && icon_url?(url) }
    end

    # blank, a path on this site ('/icon.png', not '//host'), or an http(s) address
    def icon_url?(url)
      return true if url.blank?
      return false if url.match?(/[\s\\]/) # (no spaces; browsers read a backslash as a slash: /\\host)
      (url.start_with?('/') && !url.start_with?('//')) || url.match?(%r{\Ahttps?://[^/]+}i)
    end

    def default_site_title
      # (an app class at the top level, not in its app's module: its own name)
      name = defined?(Rails) && Rails.application && (Rails.application.class.module_parent_name || Rails.application.class.name.to_s.delete_suffix('Application').presence)
      name ? name.underscore.humanize.titleize : 'VueScaffold'
    end

    # A user's own language (their preference, when still available), or nil.
    def user_locale(user, session = nil)
      code = user_choice(user, 'locale', session)
      I18n.available_locales.map(&:to_s).include?(code) ? code : nil
    end

    # The theme a page shows: the user's own, else the site's.
    def theme_for(user, session = nil) = user_theme(user, session) || site_theme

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
    # Whether `user` is a visitor (nobody signed in: the Anonymous identity).
    def visitor?(user) = principal(user).is_a?(VueScaffold::Anonymous)

    # Whether a parent model's grants reach its children (a belongs_to to
    # it): models in the permission framework. The platform's own (users,
    # groups, memberships, grants, ...: NON_PERMISSIBLES) pass nothing down:
    # a model pointing at a user or a group gets nothing from it, and
    # declares its own rule for that if it wants one (docs/authorization.md).
    def rules_pass_down?(model)
      model.is_a?(Class) && model.respond_to?(:get_query, true) && !NON_PERMISSIBLES.include?(model.name)
    end

    # How a refusal names a record: its label to whoever may read it, its
    # model's name otherwise (a hidden note's text never shows in "deleting
    # it would also delete ...")
    def refusal_label(record, user)
      readable = admin_user?(user) || (!unruled_model?(record.class) && (!record.respond_to?(:authorized_for?) || record.authorized_for?(user, 'read')))
      readable ? record.to_label.to_s : human_model_name(record.class)
    end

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
    # A text as an SQL string literal that stays one inside a condition with
    # placeholders: its question marks as chr(63) (Rails takes any ? in a
    # where's SQL for a value to bind, quoted or not). For search_sql built
    # from names and translations: quoted here, standard SQL (never the
    # connection's: configs are built at boot, before a database may exist).
    def sql_text(text, _connection = nil)
      parts = text.to_s.split('?', -1).map { |part| "'#{part.gsub("'", "''")}'" }
      parts.size == 1 ? parts.first : "(#{parts.join(' || chr(63) || ')})"
    end

    def debug(message) = config.logger&.debug(message)
  end
end
