require 'webauthn'

# Passkeys (WebAuthn) for VueScaffold::Authenticator: the options a browser
# asks its device with (navigator.credentials.create / get), and the check
# of what the device answers, with the webauthn gem. The site is the
# relying party: its host the passkey's id, its origin the only one
# accepted, its title the name the device shows.
#
# Every ceremony requires user verification (the device's fingerprint, face
# or PIN): a passkey is then two factors on its own, so signing in with one
# asks no one-time code. Sign-in passkeys are discoverable (the device
# offers the user's own: no login typed first). Each challenge is the
# session's, used once, for CHALLENGE_TTL.
module VueScaffold::Passkeys
  CHALLENGE_TTL = 5.minutes

  class Error < StandardError; end

  module_function

  def relying_party(request)
    WebAuthn::RelyingParty.new(allowed_origins: [ request.base_url ], id: request.host, name: VueScaffold.site_title.presence || request.host,
                               credential_options_timeout: CHALLENGE_TTL.in_milliseconds.to_i)
  end

  # Signing in: the options for navigator.credentials.get (any of this
  # site's passkeys on the device; its own check required)
  def sign_in_options(session, request)
    options = relying_party(request).options_for_authentication(user_verification: 'required')
    remember(session, :sign_in, options.challenge)
    options.as_json
  end

  # The passkey the device answered with, checked (signature, challenge,
  # origin, user verification, counter): [ passkey, its new counter ], or
  # Error. The challenge is gone either way.
  def sign_in!(session, request, credential)
    challenge = take(session, :sign_in) or raise Error, 'expired'
    found = nil
    webauthn, = relying_party(request).verify_authentication(credential.to_h, challenge, user_verification: true) do |answered|
      found = VueScaffold::Passkey.unscoped.includes(:user).find_by(external_id: answered.id) or raise Error, 'unknown'
    end
    [ found, webauthn.sign_count ]
  rescue WebAuthn::Error, ArgumentError, KeyError, JSON::ParserError => e
    raise Error, e.message
  end

  # Confirming it's them (the signed-in user, before a sensitive change):
  # the options for navigator.credentials.get, their own passkeys only
  def confirm_options(user, session, request)
    options = relying_party(request).options_for_authentication(user_verification: 'required', allow: user.passkeys.pluck(:external_id))
    remember(session, :confirm, options.challenge, user.id)
    options.as_json
  end

  # The device's answer, checked and one of the user's own: [ passkey, its new counter ], or Error
  def confirm!(user, session, request, credential)
    challenge = take(session, :confirm, user.id) or raise Error, 'expired'
    found = nil
    webauthn, = relying_party(request).verify_authentication(credential.to_h, challenge, user_verification: true) do |answered|
      found = user.passkeys.find_by(external_id: answered.id) or raise Error, 'not_theirs'
    end
    [ found, webauthn.sign_count ]
  rescue WebAuthn::Error, ArgumentError, KeyError, JSON::ParserError => e
    raise Error, e.message
  end

  # Adding one (the signed-in user's own): the options for
  # navigator.credentials.create, their passkeys excluded (a device asked
  # twice says it has one already)
  def registration_options(user, session, request)
    options = relying_party(request).options_for_registration(
      user: { id: user_handle(user), name: user.login, display_name: user.name.presence || user.login },
      exclude: user.passkeys.pluck(:external_id),
      authenticator_selection: { resident_key: 'required', user_verification: 'required' }
    )
    remember(session, :register, options.challenge, user.id)
    options.as_json
  end

  # The new passkey the device answered with, checked, kept for the user,
  # named after the device its browser describes (VueScaffold::UserAgent)
  def register!(user, session, request, credential, hints = nil)
    challenge = take(session, :register, user.id) or raise Error, 'expired'
    webauthn = relying_party(request).verify_registration(credential.to_h, challenge, user_verification: true)
    raise Error, 'exists' if VueScaffold::Passkey.unscoped.exists?(external_id: webauthn.id)
    VueScaffold.trusted_write do
      user.passkeys.create!(external_id: webauthn.id, public_key: webauthn.public_key, sign_count: webauthn.sign_count,
                            name: VueScaffold::TrustedDevice.client_name(request.user_agent, hints), created_ip: request.remote_ip)
    end
  rescue WebAuthn::Error, ArgumentError, KeyError, JSON::ParserError => e
    raise Error, e.message
  end

  # the user's handle on their devices: their id (no login or email, which
  # change and say who they are)
  def user_handle(user) = WebAuthn.configuration.encoder.encode(user.id.to_s)

  def remember(session, kind, challenge, user_id = nil)
    session[:vs_passkey] = { 'kind' => kind.to_s, 'challenge' => challenge, 'user_id' => user_id&.to_s, 'at' => Time.now.to_i }
  end

  # the session's challenge for that ceremony (and user), once
  def take(session, kind, user_id = nil)
    held = session.delete(:vs_passkey)
    return nil unless held.is_a?(Hash) && held['kind'] == kind.to_s && held['user_id'] == user_id&.to_s
    return nil if Time.now.to_i - held['at'].to_i > CHALLENGE_TTL.to_i
    held['challenge']
  end
end
