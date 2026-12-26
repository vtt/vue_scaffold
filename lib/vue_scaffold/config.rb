module VueScaffold
  # Host-application hooks. Configure in config/initializers/vue_scaffold.rb:
  #
  #   VueScaffold.configure do |config|
  #     config.cache = MyCache          # responds to fetch(*keys) { } and clear
  #     config.cache_version = -> { MyTranslations.timestamp }
  #   end
  class Config
    # Process-local cache for normalized configs and authorization lookups.
    attr_accessor :cache
    # Changes whenever cached, translated configuration must be rebuilt.
    # Defaults to the time translations were last loaded from the database.
    attr_accessor :cache_version
    attr_accessor :logger
    # ->(ip) { 'City, Region (CC)' or nil }: where an IP address is, for the
    # audit trail, sessions and security emails (docs/audit.md: IP locations).
    attr_accessor :ip2location
    # Base classes for the gem's controllers and mailers (names, resolved lazily).
    attr_accessor :parent_controller, :parent_mailer
    # Layout for scaffold pages (the HTML shell that boots the Vue client).
    attr_accessor :layout
    # A form's select of records (an association, a polymorphic one's
    # records): at most this many sent; more than that, the rest found by
    # its search box (asking the server: docs/forms.md, Selects). Default 100.
    attr_accessor :select_limit
    # A list's "1-25 of N": counted no further than this many rows past the
    # page shown ("of 10,025+": the last page counted when asked for). Nil
    # or 0: always exactly. Default 10,000.
    attr_accessor :list_count_limit
    # A list's CSV download (list: { csv: true }): at most this many rows
    # (the file's name says when it stopped there: ...-first-100000.csv).
    # Nil or 0: all of them. Default 100,000.
    attr_accessor :csv_download_limit
    # Upload CSV (list: { csv_upload: }): at most this many rows a file
    # (default 10,000: one transaction, replicated as one), and this many
    # bytes (default 10 MB). A file over either is refused before any row.
    attr_accessor :csv_upload_limit, :csv_upload_size
    # The sign-in pages (VueScaffold::LoginsController, for the app's own pages
    # that include VueScaffold::Authentication): their layout ('vue_scaffold/login',
    # a page of its own, by default; the app's views override its pages at
    # app/views/vue_scaffold/logins/), and where a sign-in goes when no page
    # sent it there (a path, or a proc called with the controller; '/' by default).
    attr_accessor :login_layout, :after_login_path
    # Where the sign-in pages live: nil (the default) under the mount path
    # (/admin/login, /admin/login/code, ...); a path of the app's own ('/login',
    # '/sign-in') puts them there instead (/login, /login/code, /login/password,
    # /login/reset, /login/sso, /login/remember), under the locale as the rest.
    # Their route names stay (vue_scaffold_login_path, ...), so every link and
    # redirect follows. Sign-out, the JSON endpoints and the single sign-on
    # return address (/admin/sessions/authorize) stay under the mount path.
    attr_accessor :login_path
    # The site's icon (browser tab, home screen): an image URL ('/icon.png' or
    # https://...). The site_icon setting overrides it; nil: none (browsers
    # ask for /favicon.ico). See vs_favicon_tags.
    attr_accessor :favicon
    # The site's logo (sign-in screens, the navbar's left end): an image URL,
    # like favicon. The site_logo setting overrides it; nil: none (the
    # sign-in screens show a lock, the navbar no logo).
    attr_accessor :logo
    # Single sign-on provider (VueScaffold::SSO): VueScaffold::SSO::OpenIDConnect
    # for any OpenID Connect provider, or an object with
    # authorize_url(request, attempt) and claims(code, request, attempt).
    # nil (default): the providers of sso_file, when there is one.
    attr_accessor :sso
    # Each server's own providers (each server's own issuer, client id and
    # secret: a test provider on staging, the real one in production):
    # a YAML file with ERB, not checked in (VueScaffold::SSO.load_file).
    # Default config/sso.yml; none there: no single sign-on.
    attr_accessor :sso_file
    # ->(identity) { }: called each time an account (a VueScaffold::Identity,
    # its kept claims in data['claims']: keep_claims) signs in or is linked,
    # e.g. to fetch what the app keeps from it (a photo). Its errors are
    # logged, never failing the sign-in; keep it quick (queue a job).
    attr_accessor :sso_identity_used
    # ->(claims, request) { user or nil }: who a single sign-on signs in
    # (default: the user with the claims' email; see sso_signup).
    attr_accessor :sso_user
    # Create a user (with no permissions) for an unknown email at single
    # sign-on (default false: only existing users may sign in).
    attr_accessor :sso_signup
    # The claim holding the email that matches a user at single sign-on
    # (default 'email'), or several, the first one present used:
    # %w[office365_email email].
    attr_accessor :sso_email_claim
    # An "email" claim the provider doesn't say is verified (no
    # email_verified): refused by default; true takes it. Safe only when the
    # issuer is your organization alone (a single tenant: Entra ID sends no
    # email_verified, and any tenant's admin can set any email on an account).
    attr_accessor :sso_accept_unverified_email
    # Linking provider accounts to existing users automatically, for an app
    # whose users exist before single sign-on: the users' column holding the
    # email to match (e.g. :email, or an app's own :office365_email). An
    # account linked to nobody, signing in with a (verified) email that
    # exactly one enabled, unlinked user has there, is linked to that user.
    # nil (default): no automatic linking; users connect their account
    # themselves, from their profile.
    attr_accessor :sso_link_email
    # Connecting an account held by an empty user (made by sso_signup and
    # never given anything: VueScaffold::SSO.empty_user?): the account moves
    # to the person connecting, the empty user is deleted. false (default):
    # refused, "already connected to another user".
    attr_accessor :sso_adopt_empty_users
    # What else makes a user not empty, the app's own check:
    # ->(user) { ... } false keeps them (nil: the gem's checks alone)
    attr_accessor :sso_user_empty
    # Tables whose rows pointing at a user are bookkeeping, not something
    # they hold (e.g. %w[email.push_devices]): left out of the scan
    attr_accessor :sso_user_empty_ignore
    # The dashboard at the root path (VueScaffold::Dashboard):
    #   config.dashboard do |d| d.values(...) { |user| ... } ... end
    attr_writer :dashboard

    def dashboard(&block)
      if block
        @dashboard = VueScaffold::Dashboard.new
        block.call(@dashboard)
      end
      @dashboard
    end
    # ->(controller, format) { text } for the dashboard's status report (?stat).
    attr_accessor :status_report
    # The app's own alerts (VueScaffold::Alerts, docs/design/app-alerts.md):
    # optional, off until the app declares a check, a kind or recipients:
    #   config.alerts.to = -> { %w[ops@example.org] }
    #   config.alerts.kind :disk, level: :critical, scope: :node, delay: 5.minutes
    #   config.alerts.check(:disk, every: 5.minutes, scope: :node) { |now| { 'disk:/var' => '95% full' } }
    def alerts = (@alerts ||= VueScaffold::Alerts::Settings.new)

    # (the old API, gone: the app's callables used to join replication's
    # alerts, emailed to replication.yml's recipients; replication's alerts
    # are replication's alone now)
    MOVED_ALERTS = 'config.alerts = [callables] is gone: the app declares its own with config.alerts.check / kind / to ' \
                   "(docs/alerts.md); replication's alerts take nothing from the app".freeze

    def alerts=(value)
      return @alerts = value if value.is_a?(VueScaffold::Alerts::Settings)
      raise ArgumentError, MOVED_ALERTS
    end

    def critical_alerts=(_value)
      raise ArgumentError, 'config.critical_alerts is gone: config.alerts.kind :name, level: :critical (docs/alerts.md)'
    end

    def node_own_alerts=(_value)
      raise ArgumentError, 'config.node_own_alerts is gone: config.alerts.kind :name, scope: :node (docs/alerts.md)'
    end
    # Origins besides the site's own allowed to make state-changing HTTP
    # requests (VueScaffold::OriginCheck), e.g. ['https://admin.example.com'].
    attr_accessor :allowed_origins
    # Create and restore the menus models declare (vs_config menu:) at boot.
    attr_accessor :sync_menus
    # Load the help pages (the gem's, then config.help_paths') at boot
    # (VueScaffold::Helps): missing ones made, unedited ones brought up to date.
    attr_accessor :sync_helps
    # Directories of the app's own help pages besides the gem's
    # (<dir>/<locale>/<name>.html, as the gem's config/helps); the app's
    # config/helps is one by default. A page of the same name replaces the gem's.
    attr_accessor :help_paths
    # Permission names of the app's own besides the built-in ones (and those
    # its models' actions declare with permission:), offered on the
    # Permissions screen, e.g. %w[archive publish].
    attr_accessor :permissions
    # Color themes users choose from (the navbar's user menu) and the
    # site_theme setting accepts: the gem's blue and gold, plus any the app
    # defines in CSS ([data-vs-theme="name"], docs/client.md: Color themes).
    attr_accessor :themes
    # The largest file any file column takes, in bytes: 10 MB by default (a
    # column's options max_size: can only lower it). Files go over the socket in
    # base64, a third larger, and a WebSocket message is at most 64 MB.
    attr_accessor :attachment_max_size
    # Downloads come from a disk cache of the files, each kept once under its
    # SHA-256 (written when it is first downloaded): the database is read
    # once, then Rails sends the file from disk, or nginx does
    # (X-Accel-Redirect, docs/files.md). Rails authorizes every download as
    # before; the folder must not be served by the web server. By default
    # Rails.root/tmp/cache/vue_scaffold_files (a cache: wiped, it fills
    # again); nil: from the database each time.
    attr_accessor :attachment_cache_path
    # Days a file stays in that cache, from when it was written
    # (VueScaffold::AttachmentCacheCleanupJob, daily); a file downloaded later
    # is written again. 90 by default.
    attr_accessor :attachment_cache_days
    # The fewest months of audit trail a site keeps: the audits_retention_months
    # setting (Configurations screen) can't be set lower, and is read as at
    # least this (VueScaffold::AuditPartitions.prune!). 6 by default.
    attr_accessor :audits_minimum_retention_months
    # The Active Job adapter imports run on (VueScaffold::ImportJob). :async
    # by default: a thread in the web process, nothing to set up (an import
    # stopped by a restart rolls back whole). nil: the app's own adapter
    # (Solid Queue, Sidekiq, ...; its workers must reach the file cache
    # directory, attachment_cache_path, where uploads wait).
    attr_accessor :import_queue_adapter
    # Where exports run (Export from a screen: written in the background,
    # downloaded when ready; VueScaffold::ExportJob): as import_queue_adapter
    # (:async by default; nil: the app's own adapter, its job workers).
    attr_accessor :export_queue_adapter
    # A top-level name for VueScaffold::User in the app's code, e.g. 'User'
    # (docs/authentication.md: Integrating an app with existing users). Set when code is ready (the gem's
    # to_prepare, and each configure after it), again after every reload.
    # Associations still need class_name: 'VueScaffold::User'.
    attr_accessor :alias_user
    # Top-level names for any of the gem's models, the same way:
    # { 'Group' => :group, 'Audit' => 'VueScaffold::Audit' } (the app picks
    # each name; one it defines itself stops the boot). Only second names:
    # stored types, associations' class_name, screens stay VueScaffold::...
    attr_accessor :aliases
    # The PostgreSQL role replication peers log in as (docs/design/
    # replication.md §3.2): 'vs_peer' by default. A role is the server's,
    # shared by every database there: apps sharing a PostgreSQL server each
    # set their own (its own password, granted its own database's peer
    # functions alone, its own pg_hba.conf line). The same on every node of
    # an app. A plain identifier: lowercase letters, digits, _ (63 at most).
    attr_reader :replication_role

    ROLE_NAME = /\A[a-z_][a-z0-9_]{0,62}\z/

    def replication_role=(name)
      name = name.to_s
      raise ArgumentError, "config.replication_role: a plain PostgreSQL identifier (lowercase letters, digits, _; 63 at most), not #{name.inspect}" unless name.match?(ROLE_NAME)
      @replication_role = name
    end
    # Where the gem's screens live, '/admin' by default ('/en/admin/projects';
    # the dashboard at '/admin'), leaving the site's root to the app. '/'
    # puts them at the root. Read when routes are drawn: set it in an
    # initializer, not in to_prepare (README: Mount path).
    attr_writer :mount_path

    # The mount path normalized: '/admin', or '' at the root.
    def mount_path = normalize_path(@mount_path)

    # Where the client's WebSocket connects (Action Cable), mounted by the
    # vue_scaffold routes block: '<mount path>/ws' by default ('/admin/ws'),
    # so it stays under the gem's path. Read when routes are drawn and sent
    # to the client in a meta tag (vs-cable).
    attr_writer :cable_path

    def cable_path = normalize_path(@cable_path).presence || "#{mount_path}/ws"

    private

    def normalize_path(value)
      path = value.to_s.strip.gsub(%r{/+}, '/').delete_suffix('/')
      path.empty? || path.start_with?('/') ? path : "/#{path}"
    end

    public

    def initialize
      @cache = VueScaffold::MemoryCache.new
      @cache_version = -> { VueScaffold::Translations.timestamp.to_i }
      @logger = nil
      @ip2location = nil
      @parent_controller = 'ApplicationController'
      @parent_mailer = 'ActionMailer::Base'
      @layout = 'application'
      @select_limit = 100
      @list_count_limit = 10_000
      @csv_download_limit = 100_000
      @csv_upload_limit = 10_000
      @csv_upload_size = 10 * 1024 * 1024
      @login_layout = 'vue_scaffold/login'
      @favicon = nil
      @logo = nil
      @after_login_path = nil
      @sso = nil
      @sso_file = nil
      @sso_user = nil
      @sso_signup = false
      @sso_accept_unverified_email = false
      @sso_link_email = nil
      @sso_adopt_empty_users = false
      @sso_user_empty = nil
      @sso_user_empty_ignore = []
      @sso_email_claim = 'email'
      @dashboard = nil
      @status_report = nil
      @allowed_origins = []
      @sync_menus = true
      @sync_helps = true
      @help_paths = nil # (nil: the app's config/helps)
      @permissions = []
      @themes = %w[blue gold graphite forest burgundy dark clean]
      @attachment_max_size = 10 * 1024 * 1024
      @attachment_cache_path = :default
      @attachment_cache_days = 90
      @audits_minimum_retention_months = 6
      @import_queue_adapter = :async
      @export_queue_adapter = :async
      @replication_role = 'vs_peer'
      @mount_path = '/admin'
      @cable_path = nil
    end

    def logger
      @logger || (defined?(Rails) && Rails.logger)
    end
  end

  # Default cache: an in-process store with the fetch(*keys) interface the
  # gem uses.
  class MemoryCache
    def initialize
      @store = ActiveSupport::Cache::MemoryStore.new
    end

    def fetch(*keys, &block) = @store.fetch(keys, &block)
    def clear = @store.clear
  end
end
