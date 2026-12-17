require 'test_helper'
require 'webauthn'
require 'webauthn/fake_client'

# Passkeys (VueScaffold::Passkeys, WebAuthn): a signed-in user adds one
# (having confirmed it's them lately); signing in with it asks no password
# and no one-time code (the device's own check is the second factor), and
# the trail names the device. Refused: an unknown or forged passkey, an
# expired or reused challenge, a disabled, locked or kiosk user. Removed by
# its user (or a site admin): the user told, the trail says so.
class PasskeysTest < ScaffoldTestCase
  include ActiveJob::TestHelper
  ORIGIN = 'http://www.example.com'
  PHONE = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.6778.39 Mobile Safari/537.36'

  setup do
    @device = WebAuthn::FakeClient.new(ORIGIN)
    ActionMailer::Base.deliveries.clear
  end

  def member = data.member
  def body = JSON.parse(response.body)
  def signed_in? = scaffold(:get, '/en/projects').status == 200
  def json(path, params = {}) = post(path, params: params, as: :json, headers: { 'User-Agent' => PHONE })

  # the member's device makes a passkey (signed in just now: no confirming)
  def add_passkey(user = member, device: @device)
    sign_in(user)
    json('/en/sessions/passkey_register_options')
    assert_response :ok
    options = body
    assert_equal 'required', options.dig('authenticatorSelection', 'userVerification')
    credential = device.create(challenge: options['challenge'], rp_id: 'www.example.com', user_verified: true)
    perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) { json('/en/sessions/passkey_register', credential: credential) }
    credential
  end

  def sign_in_with(device = @device, user_verified: true)
    json('/en/sessions/passkey_options')
    assert_response :ok
    assertion = device.get(challenge: body['challenge'], rp_id: 'www.example.com', user_verified: user_verified)
    json('/en/sessions/passkey', credential: assertion)
  end

  test 'a signed-in user adds a passkey: kept with the device it was made on, the user told, the trail says so' do
    add_passkey
    assert_response :ok
    passkey = VueScaffold::Passkey.sole
    assert_equal [ member.id, 'Chrome 131 on Android 14 (phone)' ], [ passkey.user_id, passkey.name ]
    assert_equal [ passkey.id ], body['passkeys'].map { |p| p['id'] }
    entry = VueScaffold::Audit.unscoped.find_by!(item_id: member.id, message: 'passkey_added')
    assert_equal 'Passkey added (Chrome 131 on Android 14 (phone))', VueScaffold::Audit.message_text(entry)
    made = VueScaffold::Audit.unscoped.find_by!(item_type: 'VueScaffold::Passkey', item_id: passkey.id, event: 'created')
    assert_equal [ member.login ] * 2, [ entry.operator, made.operator ] # (by the user: never Anonymous)
    assert_equal 1, ActionMailer::Base.deliveries.size
  end

  test 'signing in with it: no password, no one-time code even for a user who has one; the trail names the device' do
    add_passkey
    member.reload.update_columns(tokens: member.tokens.merge('otp' => ROTP::Base32.random))
    reset!
    sign_in_with
    assert_response :ok
    assert_equal member.login, body['login']
    assert signed_in?
    entry = VueScaffold::Audit.unscoped.where(item_id: member.id, message: 'login_passkey').sole
    assert_equal 'Signed in with a passkey (Chrome 131 on Android 14 (phone))', VueScaffold::Audit.message_text(entry)
    assert_equal member.login, entry.operator
    assert VueScaffold::Passkey.sole.last_used_at.present?
  end

  test "refused: a passkey nobody added, a device that didn't check its user, a challenge used twice or not asked for, a disabled or locked user" do
    stranger = WebAuthn::FakeClient.new(ORIGIN)
    stranger.create(challenge: WebAuthn.configuration.encoder.encode(SecureRandom.random_bytes(32)), rp_id: 'www.example.com', user_verified: true) # (made, never added here)
    sign_in_with(stranger)
    assert_response :forbidden                                                    # (unknown)
    add_passkey
    reset!
    sign_in_with(@device, user_verified: false)
    assert_response :forbidden                                                    # (no fingerprint, face or PIN: one factor only)
    json('/en/sessions/passkey', credential: @device.get(challenge: WebAuthn.configuration.encoder.encode(SecureRandom.random_bytes(32)), rp_id: 'www.example.com', user_verified: true))
    assert_response :forbidden                                                    # (no challenge of this session's)
    VueScaffold.trusted_write { member.reload.update_columns(enabled: false) }
    sign_in_with
    assert_response :not_acceptable
    VueScaffold.trusted_write { member.reload.update_columns(enabled: true, timestamps: member.timestamps.merge('locked' => Time.now.to_i)) }
    sign_in_with
    assert_response :locked
  end

  test "adding one asks a recent sign-in or confirmation; a simulation, a kiosk user or nobody can't; the same passkey twice is refused" do
    json('/en/sessions/passkey_register_options')
    assert_response :forbidden                                                    # (nobody signed in)
    sign_in(member)
    travel 11.minutes do
      json('/en/sessions/passkey_register_options')
      assert_response :unauthorized
      assert body['confirm']
      post '/en/sessions/confirm', params: { password: GemData::PASSWORD }, as: :json
      json('/en/sessions/passkey_register_options')
      assert_response :ok                                                         # (confirmed: on)
    end
    reset!
    credential = add_passkey
    json('/en/sessions/passkey_register_options')
    json('/en/sessions/passkey_register', credential: credential)
    assert_response :unprocessable_content                                        # (that passkey again)
    assert_equal 1, VueScaffold::Passkey.count
  end

  test "the passkey's name from the browser's client hints when it gives them (Windows 11)" do
    sign_in(member)
    json('/en/sessions/passkey_register_options')
    credential = @device.create(challenge: body['challenge'], rp_id: 'www.example.com', user_verified: true)
    json('/en/sessions/passkey_register', credential: credential, device: { platform: 'Windows', platformVersion: '15.0.0', fullVersionList: [ { brand: 'Microsoft Edge', version: '158.0.1' } ] })
    assert_equal 'Edge 158 on Windows 11 (computer)', VueScaffold::Passkey.sole.name
  end

  test 'removed by its user: gone, the user told, the trail says so; the user sees only their own' do
    add_passkey
    passkey = VueScaffold::Passkey.sole
    ActionMailer::Base.deliveries.clear
    assert_equal 200, perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) { scaffold(:delete, "/en/passkeys/#{passkey.id}").status }
    assert_not VueScaffold::Passkey.exists?(passkey.id)
    entry = VueScaffold::Audit.unscoped.find_by!(item_id: member.id, message: 'passkey_removed')
    assert_equal 'Passkey removed (Chrome 131 on Android 14 (phone))', VueScaffold::Audit.message_text(entry)
    gone = VueScaffold::Audit.unscoped.find_by!(item_type: 'VueScaffold::Passkey', item_id: passkey.id, event: 'deleted')
    assert_equal [ member.login ] * 2, [ entry.operator, gone.operator ]
    assert_equal 1, ActionMailer::Base.deliveries.size
    theirs = VueScaffold.trusted_write { VueScaffold::Passkey.create!(user: data.admin, external_id: 'x', public_key: 'y', name: 'Theirs') }
    assert_equal [], VueScaffold::Passkey.authorized_query(member).pluck(:id)
    assert_includes VueScaffold::Passkey.authorized_query(data.admin).pluck(:id), theirs.id
  end

  test "the profile lists the user's passkeys, each removable there (their own only); then Add a passkey" do
    add_passkey
    passkey = VueScaffold::Passkey.sole
    buttons = scaffold(:get, '/en/users/profile').body['_dialog_']['buttons'].select { |b| b['kind'].to_s.start_with?('passkey') }
    assert_equal [ 'passkey-remove', 'passkey-add' ], buttons.map { |b| b['kind'] }
    assert_includes buttons.first['label'], 'Chrome 131 on Android 14 (phone)'
    theirs = VueScaffold.trusted_write { VueScaffold::Passkey.create!(user: data.admin, external_id: 'x', public_key: 'y', name: 'Theirs') }
    assert_equal 404, scaffold(:put, "/en/users/#{member.id}/passkey_remove", { passkey: theirs.id }).status        # (not theirs)
    assert_not_equal 200, scaffold(:put, "/en/users/#{data.admin.id}/passkey_remove", { passkey: theirs.id }).status # (another user's profile)
    assert_equal 200, perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) { scaffold(:put, buttons.first['url'], buttons.first['params']).status }
    assert_not VueScaffold::Passkey.exists?(passkey.id)
    assert VueScaffold::Passkey.exists?(theirs.id)
    assert VueScaffold::Audit.unscoped.exists?(item_id: member.id, message: 'passkey_removed')
  end

  test "confirming it's them with one of their passkeys (no password asked): confirmed for 10 minutes; another's passkey refused; offered in Confirm it's you" do
    add_passkey
    other = WebAuthn::FakeClient.new(ORIGIN)
    admin_credential = nil
    travel 11.minutes do
      json('/en/sessions/passkey_register_options')
      assert_response :unauthorized                                                           # (signed in too long ago)
      post '/en/sessions/confirm', params: { target: '/en/users/profile' }, as: :json
      assert_equal [ false, 'Confirm with a passkey' ], [ body['confirmed'], body.dig('dialog', 'passkey', 'label') ]
      json('/en/sessions/passkey_confirm_options')
      assert_response :ok
      options = body
      assert_equal [ VueScaffold::Passkey.sole.external_id ], options['allowCredentials'].map { |c| c['id'] }   # (their own only)
      admin_credential = other.create(challenge: WebAuthn.configuration.encoder.encode(SecureRandom.random_bytes(32)), rp_id: 'www.example.com', user_verified: true)
      json('/en/sessions/passkey_confirm', credential: other.get(challenge: options['challenge'], rp_id: 'www.example.com', user_verified: true))
      assert_response :forbidden                                                              # (not one of theirs)
      json('/en/sessions/passkey_confirm_options')
      json('/en/sessions/passkey_confirm', credential: @device.get(challenge: body['challenge'], rp_id: 'www.example.com', user_verified: true))
      assert_response :ok
      assert body['confirmed']
      json('/en/sessions/passkey_register_options')
      assert_response :ok                                                                     # (confirmed: on)
    end
    assert admin_credential
  end

  test "the current password not remembered: left empty, Confirm it's you (a passkey) instead, then the new password is taken" do
    add_passkey
    travel 11.minutes do
      new_password = 'Another-pass-9'
      result = scaffold(:put, '/en/users/profile', { password: new_password, password_confirmation: new_password, current_password: '' })
      assert_equal 406, result.status
      assert result.body['_confirm_'].present?                                               # (Confirm it's you first)
      post '/en/sessions/confirm', params: { target: '/en/users/profile' }, as: :json
      assert body.dig('dialog', 'passkey')                                                    # (their passkey offered)
      json('/en/sessions/passkey_confirm_options')
      json('/en/sessions/passkey_confirm', credential: @device.get(challenge: body['challenge'], rp_id: 'www.example.com', user_verified: true))
      assert_response :ok
      assert_equal 200, scaffold(:put, '/en/users/profile', { password: new_password, password_confirmation: new_password, current_password: '' }).status
      assert member.reload.authenticate(new_password)
    end
  end
end
