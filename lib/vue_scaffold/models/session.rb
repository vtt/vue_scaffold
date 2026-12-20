# Platform model: the behaviour of VueScaffold::Session
# (app/models/vue_scaffold/session.rb includes it).
module VueScaffold::Models::Session
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable

  included do
    scaffold :private

    # Deleting a session (Security > Sessions) logs its sockets out too.
    after_destroy_commit { VueScaffold::Cable.disconnect_sessions(session_id) }
  end

  class_methods do
    # login, logout (DELETE /sessions/0), SSO and password reset set the cookie
    def vs_http_actions = %w[create authorize reset_password sso_code confirm passkey_options passkey passkey_register_options passkey_register passkey_confirm_options passkey_confirm]
    def vs_http_only?(action, id = nil) = super || (action == 'destroy' && id.to_s == '0')

    def current
      Thread.current[:current_session]
    end

    # Deletes sessions not written for longer than session_expiry (the
    # maximum session age): visitors' and signed-in users' alike, except
    # those of immutable users, which never expire. A session in use is
    # written at least every activity interval, so it is never this old.
    # Returns the number deleted. (VueScaffold::SessionsCleanupJob, daily.)
    def delete_expired!(now = Time.now)
      immutable = VueScaffold::User.unscoped.where(immutable: true).pluck(:id).map(&:to_s)
      expired = self.unscoped.where(updated_at: ...(now - VueScaffold::Security.expiry))
      expired = expired.where("data ->> 'user_id' IS NULL OR data ->> 'user_id' NOT IN (?)", immutable) if immutable.any?
      expired.delete_all
    end

    # The session store saves the hashed private id ("2::...") in session_id;
    # rows written before secure session ids hold the public id.
    def current_session_ids
      id = self.current.try(:id)
      return [] unless id
      id.respond_to?(:private_id) ? [ id.private_id, id.public_id ] : [ id.to_s ]
    end

    # whether this browser's session is a site admin's simulating someone
    def simulating_here?
      store = self.current
      store.respond_to?(:[]) && (store['simulated_user_id'] || store[:simulated_user_id]).present?
    rescue StandardError
      false
    end

    def authorized_query(user, permission = 'read', options = {})
      return self.unscoped.where(session_id: self.current_session_ids) if permission.to_s == 'create'
      return self.none unless user.is_a?(VueScaffold::User)
      simulating = user.simulated_user.present? || simulating_here?
      user = user.simulated_user if user.simulated_user
      return self.none unless user.enabled
      return self.unscoped if user.admin?
      return self.none if user.immutable # no access to the platform's models
      # this browser's session: the user's own, but not while a site admin
      # simulates them (it is the admin's)
      current = simulating ? self.none : self.unscoped.where(session_id: self.current_session_ids)
      case permission.to_s
      when 'read'
        # the sessions of the users they read (VueScaffold::User): their own
        # on every device, and others' as the Users screen shows them (group
        # managers and admins: everyone but immutable users; members: the
        # active users of their groups). Visitors' sessions: site admins only.
        of_users(VueScaffold::User.authorized_query(user, 'read')).or(current)
      when 'delete'
        # logging out: their own sessions, and those of the users they edit
        # (group managers and admins: users in no group, the users of their
        # groups they cover)
        of_users(VueScaffold::User.authorized_query(user, 'update')).or(current)
      else
        current # (no editing on this screen: actions: update: false)
      end
    end

    # sessions signed in as one of `users`
    def of_users(users)
      self.unscoped.where("data ->> 'user_id' IN (#{users.unscope(:order).select(Arel.sql('CAST(users.id AS text)')).to_sql})")
    end

    def create_authorized_for?(user, record = nil, options ={})
      true
    end

    # The dashboard: anyone reaches the root; what it shows follows the
    # dashboard permission (action_root)
    def root_authorized_for?(user, record = nil, options = {}) = true

    # (signing in: anyone; the code decides)
    def sso_code_authorized_for?(user, record = nil, options = {}) = true
    def confirm_authorized_for?(user, record = nil, options = {}) = true # (the signed-in user's own: checked by the action)
    # (passkeys: signing in, anyone; adding one, the signed-in user's own: checked by the action)
    def passkey_options_authorized_for?(user, record = nil, options = {}) = true
    def passkey_authorized_for?(user, record = nil, options = {}) = true
    def passkey_register_options_authorized_for?(user, record = nil, options = {}) = true
    def passkey_register_authorized_for?(user, record = nil, options = {}) = true
    def passkey_confirm_options_authorized_for?(user, record = nil, options = {}) = true
    def passkey_confirm_authorized_for?(user, record = nil, options = {}) = true

    def reset_password_authorized_for?(user, record = nil, options = {})
      true
    end

    def vs_config
      {
        menu: [
          { name: 'security', i18n: 'scaffold.texts.security', label: 'Security', icon: 'fa-lock', order: 7000 },
          { name: 'security.sessions', parent: 'security', i18n: 'activerecord.models.session,2', label: 'Sessions', icon: 'fa-desktop', order: 500 }
        ],
        actions: { create: false, update: false, mark: false, delete: { label: :'security.actions.logout', icon: 'fa-sign-out-alt' },
                   root: { menu: false } }, # (the dashboard: the site root)
        list: {
          columns: [ :ip_address, :login, :url, :client, :updated_at ]
        },
        show: {
          columns: [ :id, :ip_address, :login, :url, :client, :created_at, :updated_at ]
        },
        columns: {
          ip_address: { css_class: 'vs-center', search_sql: "data ->> 'ip_address'", sort_sql: "data ->> 'ip_address'" },
          login: { search_sql: "data ->> 'login'", sort_sql: "data ->> 'login'" },
          url: { search_sql: "data ->> 'url'", sort_sql: "data ->> 'url'" },
          client: { search_sql: "data ->> 'client'", sort_sql: "data ->> 'client'" },
          # not listed: the default sort's first key (signed in first, guests after)
          guest: { sort_sql: "(data ->> 'login') IS NULL" }
        },
        search: {
          text: [ :ip_address, :login, :client, :url ]
        },
        sorting: { guest: :asc, updated_at: :desc } # (the signed-in ones' latest first, then the guests': not every visitor's on top)
      }
    end
  end

  def cache_key(timestamp = true, *args)
    "#{super}/#{VueScaffold::Session.current.try(:id)}"
  end

  def client
    data['client']
  end

  def ip_address
    data['ip_address']
  end

  def login
    data['login']
  end

  def name
    data['name']
  end

  def url
    data['url']
  end

  def timestamp
    data['timestamp']
  end

  def to_label
    self.login
  end

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def session_ip_address_column(record, config)
      ip = VueScaffold.displayable_ip(record.ip_address)
      return { style: nil, value: '' } unless ip
      location = VueScaffold.ip_location(ip)
      { style: nil, value: "#{ip}#{(' (' + location + ')') if location}", html: "#{ERB::Util.h(ip)}#{('<br>(' + ERB::Util.h(location) + ')') if location}" }
    end
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    # The dashboard at the root path: the widgets the user sees
    # (config.dashboard), or one of them (widget=<id>, to refresh it); or the
    # status report with ?stat (config.status_report). Someone signed in
    # without the dashboard permission: their profile.
    def action_root
      # the dashboard permission (site-wide): without it, no widgets and no status report
      allowed = !!VueScaffold.principal(@user).try(:site_permission?, 'dashboard') # (visitors: when granted to the Anonymous group)
      return halt(:forbidden) if params.key?('stat') && !allowed
      return respond(@json.merge('stats' => VueScaffold.config.status_report&.call(self, :text))) if params.key?('stat')
      unless allowed
        @json['_dashboard_'] = { 'widgets' => [] }
        # someone signed in with no dashboard: their profile opened instead (not on a widget's refresh)
        @json['_open_'] = VueScaffold::User.vs_collection_path('profile') if params['widget'].blank? && VueScaffold::User.profile_authorized_for?(@user)
        return respond(@json)
      end
      widgets = VueScaffold.config.dashboard&.payload(@user, id: params['widget'].presence) || []
      respond(@json.merge('_dashboard_' => { 'widgets' => widgets, 'widget' => params['widget'].presence }.compact))
    end
  end
end
