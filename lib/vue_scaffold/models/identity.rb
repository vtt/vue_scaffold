# Platform model: the behaviour of VueScaffold::Identity
# (app/models/vue_scaffold/identity.rb includes it).
#
# A single sign-on account linked to a user: the provider (issuer) and the
# account there (subject), unique together, so an account belongs to one
# user, ever; a user has at most one per provider (work and personal ones
# from different providers). Made only by single sign-on itself: the user
# connecting it (signed in, from the profile), config.sso_link_email, or
# sso_signup. The user removes their own, never their last way in (a
# password, or another one); site admins remove any. Removing one ends the
# sessions signed in with it and emails the user.
module VueScaffold::Models::Identity
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing

    belongs_to :user, inverse_of: :identities

    validates :issuer, :subject, presence: true
    validates :subject, uniqueness: { scope: :issuer }   # (one account, one user)
    validates :issuer, uniqueness: { scope: :user_id }   # (one per provider per user)

    before_destroy :check_again_in_turn
    after_destroy_commit :end_sessions_and_notify
  end

  class_methods do
    # The Provider column searched as shown: a configured provider's name, its
    # key, or the issuer (whose host an unconfigured one shows)
    def provider_search_sql
      names = VueScaffold::SSO.providers.keys.filter_map { |key| (name = VueScaffold::SSO.name(key)) && [ key.to_s, name ] }
      cases = names.map { |key, name| "WHEN #{VueScaffold.sql_text(key, connection)} THEN #{VueScaffold.sql_text(name, connection)}" }.join(' ')
      "concat_ws(' ', identities.provider, #{cases.empty? ? 'NULL' : "CASE identities.provider #{cases} END"}, identities.issuer)"
    end

    # Site admins: everyone's. A user: their own, to read and remove (the
    # record rule keeps their last way in). Nobody makes or changes one
    # here: single sign-on does.
    def authorized_query(user, permission = 'read', options = {})
      return none unless user.is_a?(VueScaffold::User) && user.enabled
      user = user.simulated_user if user.simulated_user
      return unscoped if user.admin?
      return none if user.immutable
      %w[read delete].include?(permission.to_s) ? unscoped.where(user_id: user.id) : none
    end

    def authorized_for?(user, permission = 'read', options = {})
      return false unless user.is_a?(VueScaffold::User) && user.enabled
      user = user.simulated_user if user.simulated_user
      return true if user.admin? && !%w[create update].include?(permission.to_s)
      return false if user.immutable
      %w[read delete].include?(permission.to_s)
    end

    def create_authorized_for?(user, record = nil, options = {}) = false
    def update_authorized_for?(user, record = nil, options = {}) = false

    # deleted ones: site admins only
    def recycle_scope(user, audits, permission = 'recycle')
      VueScaffold.admin_user?(user) ? audits : audits.none
    end

    # its own screen under Security (site admins: every user's, to find and
    # remove; a user sees their own, as on their profile), and in a user's
    def vs_config
      {
        menu: { name: 'security.identities', parent: 'security.sessions', i18n: 'activerecord.models.identity,2', label: 'Sign-in methods', icon: 'fa-id-card', order: 100 },
        actions: { create: false, update: false },
        list: { columns: [ :user, :provider, :email, :subject, :last_used_at, :created_at ] },
        search: { text: [ :email, :subject, :provider, :issuer ] },
        show: { columns: [ :user, :provider, :issuer, :subject, :email, :last_used_at, :last_used_ip, :created_at ] },
        columns: { provider: { sort_sql: 'provider', search_sql: provider_search_sql } }, # (searched as shown: its name, key or issuer)
        sorting: { created_at: :asc }
      }
    end
  end

  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User) && user.enabled
    user = user.simulated_user if user.simulated_user
    return true if user.admin? && !%w[create update].include?(permission.to_s)
    return false if user.immutable || user_id != user.id
    case permission.to_s
    when 'read' then true
    when 'delete' then other_way_in? # (never the user's last way in)
    else false
    end
  end

  # Whether the user can still sign in without it: a password, or another one
  # of a provider still configured
  def other_way_in?
    return true if user.password_digest.present?
    VueScaffold::Identity.where(user_id: user_id).where.not(id: id).any?(&:usable?)
  end

  # Whether it still signs in: its provider is configured (by key, or by its
  # issuer when the key changed)
  def usable?
    VueScaffold::SSO.key?(provider) || VueScaffold::SSO.providers.keys.any? { |key| VueScaffold::SSO.declared_issuer(key) == issuer.to_s.chomp('/') }
  end

  # The provider's own label when it is still configured with one, else its
  # issuer's host (login.microsoftonline.com)
  def provider_label
    key = provider.to_s
    key = VueScaffold::SSO.providers.find { |_k, p| p.respond_to?(:issuer) && p.issuer.to_s.chomp('/') == issuer.to_s.chomp('/') }&.first.to_s unless VueScaffold::SSO.key?(key)
    (VueScaffold::SSO.name(key) if VueScaffold::SSO.key?(key)) || (URI(issuer.to_s).host rescue nil) || issuer.to_s
  end

  def to_label = [ provider_label, (email.presence && "(#{email})") ].compact.join(' ')

  private

  # Removals of one user's sign-in methods take turns (the user's row locked
  # till this one commits), then this one is judged again: two at once can't
  # both see the other and leave the user with no way in.
  def check_again_in_turn
    return unless VueScaffold::WriteGuard.active? # (the system's: a user's own delete takes them all)
    VueScaffold::User.unscoped.lock.where(id: user_id).pick(:id)
    VueScaffold::WriteGuard.check!(self, 'delete')
  end

  # its sessions end (signed in with it); the user hears of it, unless the
  # user is going too
  def end_sessions_and_notify
    sessions = ActiveRecord::SessionStore::Session.where("data->>'vs_identity_id' = ?", id.to_s)
    ids = sessions.pluck(:session_id)
    if ids.any?
      VueScaffold::Cable.disconnect_sessions(ids)
      sessions.delete_all
    end
    owner = VueScaffold::User.unscoped.find_by(id: user_id)
    VueScaffold::SecurityMailer.sign_in_method_notice(owner, to_label, added: false).deliver_later if owner
  end

  # List/show column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def identity_provider_column(record, config) = { style: nil, value: record.provider_label }
  end
end
