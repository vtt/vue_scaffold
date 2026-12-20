# Platform model: the behaviour of VueScaffold::TrustedDevice
# (app/models/vue_scaffold/trusted_device.rb includes it).
#
# A device a user chose to stay signed in on ("Stay signed in on this
# device?", after a sign-in: the sign-in pages or the login dialog): the browser keeps a random
# token in an HttpOnly cookie (COOKIE), this its SHA-256 only. A request with
# no session (or one timed out) and a valid token gets a new session
# (VueScaffold::Authentication; auth 'device'), with no password or code.
#
# Off until a site turns it on: session_trusted_device_days (0, the default:
# no trusted devices; 30, say: a device unused that long stops working), and goes when the user signs out on it, changes
# their password, turns a one-time password on or off, is disabled or made
# immutable, or signs out everywhere (the current device stays); the user
# removes their own (profile), site admins any. Immutable (kiosk) users,
# locked users and users who must change their password never resume.
module VueScaffold::Models::TrustedDevice
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable

  COOKIE = :vs_device

  included do
    scaffold :private, :auditing

    belongs_to :user, inverse_of: :trusted_devices
    validates :token_digest, presence: true, uniqueness: true
  end

  class_methods do
    def days = VueScaffold::Configuration.int('session_trusted_device_days', 0)
    def enabled? = days.positive?
    def digest(token) = OpenSSL::Digest::SHA256.hexdigest(token.to_s)

    # Remembers this browser for the user: a new token in its cookie
    def remember!(user, controller)
      return nil unless enabled? && user.enabled && !user.immutable
      token = SecureRandom.urlsafe_base64(32)
      request = controller.request
      device = VueScaffold.trusted_write do
        create!(user: user, token_digest: digest(token), name: client_name(request.user_agent), created_ip: request.remote_ip,
                last_used_at: Time.now, last_used_ip: request.remote_ip)
      end
      write_cookie(controller, token)
      VueScaffold::Audit.generate(event: :security, item_type: 'VueScaffold::User', item_id: user.id, message: 'device_remembered', meta: audit_meta(request.user_agent, device))
      device
    end

    # This browser's device, when its token is valid and its user may resume
    # (else nil: an expired or revoked token's cookie is dropped)
    def from(controller)
      token = controller.send(:cookies)[COOKIE]
      return nil if token.blank?
      device = enabled? && unscoped.includes(:user).find_by(token_digest: digest(token))
      return device if device&.usable?
      device.destroy_quietly if device && device.expired?
      controller.send(:cookies).delete(COOKIE, path: '/')
      nil
    end

    # Forgets this browser's device (signing out on it)
    def forget!(controller)
      token = controller.send(:cookies)[COOKIE]
      unscoped.where(token_digest: digest(token)).find_each(&:destroy_quietly) if token.present?
      controller.send(:cookies).delete(COOKIE, path: '/')
    end

    # Every device of the user goes (but `except`, a token digest)
    def revoke!(user_id, except: nil)
      devices = unscoped.where(user_id: user_id)
      devices = devices.where.not(token_digest: except) if except
      devices.find_each(&:destroy_quietly)
    end

    # Devices unused for longer than the setting (VueScaffold::SessionsCleanupJob)
    def delete_expired!(now = Time.now)
      return unscoped.delete_all unless enabled?
      unscoped.where(last_used_at: ...(now - days.days)).delete_all
    end

    def write_cookie(controller, token)
      controller.send(:cookies)[COOKIE] = { value: token, httponly: true, secure: controller.request.ssl?, same_site: :lax, path: '/', expires: days.days.from_now }
    end

    # "Firefox on Linux", "Safari on iPhone"
    # its name: what its browser says it is ("Chrome 131 on Android 14
    # (phone)", VueScaffold::UserAgent), in the site's default language
    def client_name(agent, hints = nil) = I18n.with_locale(I18n.default_locale) { VueScaffold::UserAgent.describe(agent, hints)['label'] }

    # What an audit of its use says (device: its description as it is then,
    # fixed; the browser, system and kind apart; its User-Agent as sent; the
    # device's id)
    def audit_meta(agent, device = nil, hints = nil)
      described = I18n.with_locale(I18n.default_locale) { VueScaffold::UserAgent.describe(agent, hints) }
      { 'device' => described['label'], 'browser' => described['browser'], 'system' => described['system'], 'kind' => described['kind'],
        'user_agent' => agent.to_s.first(500).presence, 'device_id' => device&.id }.compact
    end

    # Site admins: everyone's. A user: their own, to read and remove. Made
    # only by signing in; never changed here.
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

    # its own screen under Security (site admins: every user's, to find and
    # remove; a user sees their own, as on their profile), and in a user's
    def vs_config
      {
        menu: { name: 'security.trusted_devices', parent: 'security.sessions', i18n: 'activerecord.models.trusted_device,2', label: 'Remembered devices', icon: 'fa-laptop', order: 200 },
        actions: { create: false, update: false },
        list: { columns: [ :user, :name, :last_used_at, :last_used_ip, :created_at ] },
        search: { text: [ :name, :last_used_ip, :created_ip ] },
        show: { columns: [ :user, :name, :created_ip, :created_at, :last_used_at, :last_used_ip ] },
        sorting: { last_used_at: :desc }
      }
    end
  end

  def expired? = last_used_at < self.class.days.days.ago
  def usable? = !expired? && user && user.enabled && !user.immutable && !user.force_password_change && !VueScaffold::Authenticator.locked?(user)

  # this browser resumed with it: its use recorded, its cookie renewed (the
  # unused-days count starts again)
  def used!(controller)
    update_columns(last_used_at: Time.now, last_used_ip: controller.request.remote_ip)
    self.class.write_cookie(controller, controller.send(:cookies)[self.class::COOKIE])
  end

  # gone without the audit of an ordinary delete (the security entry says why)
  def destroy_quietly = VueScaffold.trusted_write { VueScaffold::Audit.disable { destroy } }

  def to_label = "#{name} (#{last_used_at&.to_date})"
end
