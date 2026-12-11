# Platform model: the behaviour of VueScaffold::Passkey
# (app/models/vue_scaffold/passkey.rb includes it).
#
# A passkey of a user (WebAuthn): their device (a phone, a laptop, a
# security key) keeps the private key and signs in with it after its own
# check (fingerprint, face, PIN); this keeps the credential's id, its public
# key and signature counter, and the device it was made on. Made only by
# the user, on their own security screens (VueScaffold::Passkeys); signing
# in with one asks no password or one-time code (VueScaffold::Authenticator
# #passkey_sign_in). The user removes their own, site admins any.
module VueScaffold::Models::Passkey
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable

  included do
    scaffold :private, :auditing

    belongs_to :user, inverse_of: :passkeys
    validates :external_id, presence: true, uniqueness: true
    validates :public_key, presence: true
    after_destroy_commit :removed_notice, unless: :destroyed_by_association # (however it goes: its user told, the trail says so; not with its user)
  end

  class_methods do
    # Site admins: everyone's. A user: their own, to read and remove. Made
    # only through the ceremony (VueScaffold::Passkeys); never changed here.
    def authorized_query(user, permission = 'read', options = {})
      return none unless user.is_a?(VueScaffold::User) && user.enabled
      user = user.simulated_user if user.simulated_user
      return unscoped if user.admin? && %w[read delete].include?(permission.to_s)
      return none if user.immutable
      %w[read delete].include?(permission.to_s) ? unscoped.where(user_id: user.id) : none
    end

    def create_authorized_for?(user, record = nil, options = {}) = false
    def update_authorized_for?(user, record = nil, options = {}) = false
    def recycle_scope(user, audits, permission = 'recycle') = VueScaffold.admin_user?(user) ? audits : audits.none

    # its own screen under Security, beside Remembered devices (site admins:
    # every user's, to find and remove; a user sees their own), and in a user's
    def vs_config
      {
        menu: { name: 'security.passkeys', parent: 'security.sessions', i18n: 'activerecord.models.passkey,2', label: 'Passkeys', icon: 'fa-key', order: 250 },
        actions: { create: false, update: false },
        list: { columns: [ :user, :name, :last_used_at, :last_used_ip, :created_at ] },
        search: { text: [ :name, :last_used_ip, :created_ip ] },
        show: { columns: [ :user, :name, :created_ip, :created_at, :last_used_at, :last_used_ip ] },
        sorting: { last_used_at: :desc }
      }
    end
  end

  # (the counter and its use: the ceremony's, never an audited change)
  def used!(sign_count, ip)
    VueScaffold.trusted_write { update_columns(sign_count: sign_count.to_i, last_used_at: Time.now, last_used_ip: ip) } # (the system's: no user signed in yet to judge it by)
  end

  # removed (by its user, or a site admin): the user's security entry and email
  def removed_notice
    owner = VueScaffold::User.unscoped.find_by(id: user_id) or return
    VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: owner.id, message: 'passkey_removed',
                                meta: { 'device' => name, 'passkey' => name, 'passkey_id' => id }.compact)
    VueScaffold::SecurityMailer.sign_in_method_notice(owner, I18n.t('security.labels.passkey'), added: false).deliver_later
  end

  def to_label = [ name, (I18n.l(created_at.to_date) if created_at) ].compact.join(' · ')
end
