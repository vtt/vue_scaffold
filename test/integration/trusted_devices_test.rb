require 'test_helper'

# Trusted devices (VueScaffold::TrustedDevice): off until a site turns them
# on; then, after a sign-in (the pages, or the dialog as JSON), "Stay signed in on this
# device?" once; a yes leaves a token in an HttpOnly cookie (its digest
# alone stored) that signs the browser in again when its session is gone;
# a change that should sign the user out (password, one-time password,
# disabled, immutable) or signing out on it ends it; unused too long, it
# stops working; kiosk, locked and must-change-password users never resume.
class TrustedDevicesTest < ScaffoldTestCase
  def setting(name, value)
    VueScaffold::Configuration.find_or_initialize_by(name: name).tap { |c| c.category = 'integer'; c.value = value.to_s }.then { |c| VueScaffold.trusted_write { c.save! } }
    VueScaffold::Model.clear_configs
  end

  def member = data.member
  def device_cookie = cookies[VueScaffold::TrustedDevice::COOKIE.to_s]
  def sign_in_page(user = member) = post('/en/login', params: { login: user.login, password: GemData::PASSWORD })

  # the session gone (expired, deleted): only the device cookie left
  def lose_session
    cookies.delete(VueScaffold::Cable.session_key)
  end

  def remember(user = member)
    get '/secret'
    sign_in_page(user)
    assert_redirected_to '/en/login/remember'
    follow_redirect!
    post '/en/login/remember', params: { remember: '1' }
    assert_redirected_to '/secret'
  end

  test 'off (the default): no question, straight back to the page' do
    get '/secret'
    sign_in_page
    assert_redirected_to '/secret'
    assert_nil device_cookie
  end

  test 'on: asked once after signing in; yes: a token in an HttpOnly cookie, its digest alone kept' do
    setting('session_trusted_device_days', 30)
    get '/secret'
    sign_in_page
    assert_redirected_to '/en/login/remember'
    follow_redirect!
    assert_response :ok
    assert_select 'button[name=remember][value="1"]'
    post '/en/login/remember', params: { remember: '1' }
    assert_redirected_to '/secret'
    assert device_cookie.present?
    assert_match(/HttpOnly/i, response.headers['Set-Cookie'].to_s)
    assert_match(/SameSite=Lax/i, response.headers['Set-Cookie'].to_s)
    device = VueScaffold::TrustedDevice.sole
    assert_equal member.id, device.user_id
    assert_equal VueScaffold::TrustedDevice.digest(device_cookie), device.token_digest
    assert_not_equal device_cookie, device.token_digest
    assert VueScaffold::Audit.unscoped.exists?(item_id: member.id, message: 'device_remembered')
  end

  # the login dialog's own sign-in (JSON), then its question, by the same rule
  def sign_in_dialog(user = member) = post('/en/sessions', params: { login: user.login, password: GemData::PASSWORD }, as: :json)
  def offer = (get('/en/login/remember', as: :json) && response.parsed_body)

  test 'the login dialog asks too: the offer as JSON, a yes remembers this browser (204), asked once' do
    setting('session_trusted_device_days', 30)
    sign_in_dialog
    assert_response :ok
    assert_equal({ 'offer' => true, 'days' => 30 }, offer)
    post '/en/login/remember', params: { remember: '1' }, as: :json
    assert_response :no_content
    assert device_cookie.present?
    assert_equal member.id, VueScaffold::TrustedDevice.sole.user_id
    assert_equal false, offer['offer'] # (asked: not again this session)
    lose_session
    get '/secret'
    assert_response :ok # (the device signs it in again)
  end

  test 'the dialog: not now keeps nothing; off, or not signed in, never offered; the answer without a session refused' do
    setting('session_trusted_device_days', 30)
    sign_in_dialog
    post '/en/login/remember', params: { remember: '0' }, as: :json
    assert_response :no_content
    assert_nil device_cookie
    assert_empty VueScaffold::TrustedDevice.all
    assert_equal false, offer['offer']
    reset!
    assert_equal false, offer['offer']
    post '/en/login/remember', params: { remember: '1' }, as: :json
    assert_response :unauthorized
    setting('session_trusted_device_days', 0)
    sign_in_dialog
    assert_equal({ 'offer' => false, 'days' => 0 }, offer)
  end

  test 'the dialog is told where to ask (a meta tag of the layout)' do
    get '/en/projects'
    assert_select 'meta[name="vs-session-remember"][content="/en/login/remember"]'
  end

  test 'only a sign-in just now may remember its browser (not an old session)' do
    setting('session_trusted_device_days', 30)
    get '/secret'
    sign_in_page
    travel(VueScaffold::Authenticator::RECENT_SIGN_IN + 1.minute) do
      post '/en/login/remember', params: { remember: '1' }
      assert_redirected_to '/secret'
      assert_nil device_cookie
      assert_empty VueScaffold::TrustedDevice.all
    end
  end

  test 'forgetting this browser: its device goes, the session stays' do
    setting('session_trusted_device_days', 30)
    remember
    delete '/en/login/remember', headers: { 'Origin' => 'http://www.example.com' }
    assert_response :no_content
    assert_empty VueScaffold::TrustedDevice.all
    assert device_cookie.blank?
    get '/secret'
    assert_equal 'secret member', response.body
  end

  test 'not now: nothing kept' do
    setting('session_trusted_device_days', 30)
    get '/secret'
    sign_in_page
    post '/en/login/remember', params: { remember: '0' }
    assert_redirected_to '/secret'
    assert_nil device_cookie
    assert_empty VueScaffold::TrustedDevice.all
  end

  test 'the session gone: the device signs the browser in again, no password; recorded' do
    setting('session_trusted_device_days', 30)
    remember
    lose_session
    get '/secret'
    assert_equal 'secret member', response.body
    assert VueScaffold::Audit.unscoped.exists?(item_id: member.id, message: 'login_device')
    assert VueScaffold::TrustedDevice.sole.last_used_at > 1.minute.ago
    get '/secret'
    assert_equal 'secret member', response.body                                                  # (a session again: not asked)
  end

  test 'the audit says which device: its browser, system and kind as sent then, fixed; its name the same' do
    setting('session_trusted_device_days', 30)
    phone = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.6778.39 Mobile Safari/537.36'
    get '/secret', headers: { 'User-Agent' => phone }
    post '/en/login', params: { login: member.login, password: GemData::PASSWORD }, headers: { 'User-Agent' => phone }
    follow_redirect!(headers: { 'User-Agent' => phone })
    post '/en/login/remember', params: { remember: '1' }, headers: { 'User-Agent' => phone }
    device = VueScaffold::TrustedDevice.sole
    assert_equal 'Chrome 131 on Android 14 (phone)', device.name
    remembered = VueScaffold::Audit.unscoped.find_by!(item_id: member.id, message: 'device_remembered')
    assert_equal 'Stayed signed in on a device (Chrome 131 on Android 14 (phone))', VueScaffold::Audit.message_text(remembered)
    assert_equal member.login, remembered.operator # (by the user: never Anonymous)
    lose_session
    get '/secret', headers: { 'User-Agent' => phone }
    used = VueScaffold::Audit.unscoped.find_by!(item_id: member.id, message: 'login_device')
    assert_equal({ 'device' => 'Chrome 131 on Android 14 (phone)', 'browser' => 'Chrome 131', 'system' => 'Android 14', 'kind' => 'phone', 'user_agent' => phone, 'device_id' => device.id }, used.meta)
    assert_equal 'A remembered device signed in (Chrome 131 on Android 14 (phone))', VueScaffold::Audit.message_text(used)
    assert_equal member.login, used.operator
    used.update_columns(meta: nil)
    assert_equal 'A remembered device signed in (an unknown device)', VueScaffold::Audit.message_text(used)   # (an older entry)
  end

  test 'a User-Agent described: browser and version, system and version, kind' do
    {
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1' => 'Safari 17 on iOS 17.5 (phone)',
      'Mozilla/5.0 (iPad; CPU OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/130.0 Mobile/15E148 Safari/604.1' => 'Chrome 130 on iPadOS 17 (tablet)',
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0' => 'Edge 131 on Windows (computer)',
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:133.0) Gecko/20100101 Firefox/133.0' => 'Firefox 133 on macOS (computer)',
      'Mozilla/5.0 (Linux; Android 13; SM-X700) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/25.0 Chrome/121.0.0.0 Safari/537.36' => 'Samsung Internet 25 on Android 13 (tablet)',
      'curl/8.5.0' => 'curl/8.5.0', '' => 'an unknown device'
    }.each { |agent, label| assert_equal label, VueScaffold::UserAgent.describe(agent)['label'], agent }
  end

  test "client hints better the User-Agent's guess: Windows 11 apart from 10, the brand, the model; a desktop's User-Agent on a touch screen is a phone or tablet" do
    edge = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36 Edg/158.0.0.0'
    brands = [ { 'brand' => 'Not A;Brand', 'version' => '99' }, { 'brand' => 'Chromium', 'version' => '158.0.1' }, { 'brand' => 'Microsoft Edge', 'version' => '158.0.1' } ]
    label = ->(agent, hints) { VueScaffold::UserAgent.describe(agent, hints)['label'] }
    assert_equal 'Edge 158 on Windows 11 (computer)', label.(edge, { 'platform' => 'Windows', 'platformVersion' => '15.0.0', 'fullVersionList' => brands })
    assert_equal 'Edge 158 on Windows 10 (computer)', label.(edge, { 'platform' => 'Windows', 'platformVersion' => '10.0.0', 'fullVersionList' => brands })
    brave = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36'
    brave_brands = [ { 'brand' => 'Brave', 'version' => '158' }, { 'brand' => 'Chromium', 'version' => '158' }, { 'brand' => 'Not A;Brand', 'version' => '24' } ]
    assert_equal 'Brave 158 on Android 14 · Pixel 8 (phone)', label.(brave, { 'platform' => 'Android', 'platformVersion' => '14.0.0', 'model' => 'Pixel 8', 'mobile' => true, 'brands' => brave_brands })
    assert_equal 'Brave 158 on Android (phone)', label.(brave, { 'platform' => 'Linux', 'mobile' => false, 'touch' => true, 'small' => true, 'brands' => brave_brands }) # (hiding its platform: its touch screen tells)
    assert_equal 'Brave 158 on Linux (computer)', label.(brave, { 'platform' => 'Linux', 'touch' => false, 'brands' => brave_brands })
    assert_equal 'Chrome 158 on macOS 14.5 (computer)', label.('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36',
                                                             { 'platform' => 'macOS', 'platformVersion' => '14.5.0', 'brands' => [ { 'brand' => 'Google Chrome', 'version' => '158' } ] })
    assert_equal 'Edge 158 on Windows (computer)', label.(edge, {})                                       # (none: the User-Agent's)
  end

  test "the dialog's resume: 204 with a remembered device, 401 without" do
    setting('session_trusted_device_days', 30)
    origin = { 'Origin' => 'http://www.example.com' } # (the dialog's fetch, from the site's own page)
    post '/en/login/resume', headers: origin
    assert_response :unauthorized
    remember
    lose_session
    post '/en/login/resume', headers: origin
    assert_response :no_content
  end

  test 'signing out on it forgets it; a new password, a one-time password, disabling end every device' do
    setting('session_trusted_device_days', 30)
    remember
    post '/en/logout'
    assert_empty VueScaffold::TrustedDevice.all
    assert device_cookie.blank?
    { password: ->(u) { u.update!(password: 'Another-pass-2', password_confirmation: 'Another-pass-2') },
      otp: ->(u) { u.tokens['otp'] = ROTP::Base32.random; VueScaffold.trusted_write { u.save!(validate: false) } },
      disabled: ->(u) { VueScaffold.trusted_write { u.update!(enabled: false) } } }.each do |name, change|
      reset!
      user = user("u#{name}")
      remember(user)
      VueScaffold.trusted_write { change.call(user.reload) }
      assert_empty VueScaffold::TrustedDevice.where(user_id: user.id), name
      lose_session
      get '/secret'
      assert_redirected_to '/en/login', name
    end
  end

  test 'unused for longer than the setting: no longer signs in, and goes' do
    setting('session_trusted_device_days', 30)
    remember
    VueScaffold::TrustedDevice.sole.update_columns(last_used_at: 31.days.ago)
    lose_session
    get '/secret'
    assert_redirected_to '/en/login'
    assert_empty VueScaffold::TrustedDevice.all
    remember
    VueScaffold::TrustedDevice.sole.update_columns(last_used_at: 31.days.ago)
    assert_equal 1, VueScaffold::TrustedDevice.delete_expired!                                   # (the daily cleanup)
  end

  test "kiosk users aren't asked; a locked user or one who must change the password doesn't resume" do
    setting('session_trusted_device_days', 30)
    kiosk = user('kiosk', immutable: true)
    get '/secret'
    sign_in_page(kiosk)
    assert_redirected_to '/secret'
    reset!
    remember
    locked = member.reload
    locked.timestamps['locked'] = Time.now.to_i
    VueScaffold.trusted_write { locked.save!(validate: false) }
    lose_session
    get '/secret'
    assert_redirected_to '/en/login'
    changing = member.reload
    changing.timestamps['locked'] = 0
    changing.force_password_change = true
    VueScaffold.trusted_write { changing.save!(validate: false) }
    get '/secret'
    assert_redirected_to '/en/login'
  end

  test 'signing out everywhere: every other device goes, this one stays' do
    setting('session_trusted_device_days', 30)
    remember
    mine = VueScaffold::TrustedDevice.sole
    other = VueScaffold.trusted_write { VueScaffold::TrustedDevice.create!(user: member, token_digest: VueScaffold::TrustedDevice.digest('elsewhere'), name: 'Other', last_used_at: Time.now) }
    VueScaffold::TrustedDevice.revoke!(member.id, except: mine.token_digest)
    assert_equal [ mine.id ], VueScaffold::TrustedDevice.pluck(:id)
    assert_not VueScaffold::TrustedDevice.exists?(other.id)
  end

  test "who sees them: a user their own (and removes them), site admins everyone's; nobody makes or changes one" do
    setting('session_trusted_device_days', 30)
    mine = VueScaffold.trusted_write { VueScaffold::TrustedDevice.create!(user: member, token_digest: 'a' * 64, name: 'Mine', last_used_at: Time.now) }
    theirs = VueScaffold.trusted_write { VueScaffold::TrustedDevice.create!(user: data.admin, token_digest: 'b' * 64, name: 'Theirs', last_used_at: Time.now) }
    assert_equal [ mine.id ], VueScaffold::TrustedDevice.authorized_query(member, 'read').pluck(:id)
    assert_equal [ mine.id ], VueScaffold::TrustedDevice.authorized_query(member, 'delete').pluck(:id)
    assert_equal [ mine.id, theirs.id ].sort, VueScaffold::TrustedDevice.authorized_query(data.admin, 'read').pluck(:id).sort
    assert VueScaffold.denied_query?(VueScaffold::TrustedDevice.authorized_query(data.admin, 'update'))
    assert_not VueScaffold::TrustedDevice.create_authorized_for?(data.admin)
  end

  test "Remembered devices, its own screen: an admin finds anyone's (searched by name or address) and removes it; a member sees only their own" do
    setting('session_trusted_device_days', 30)
    mine = VueScaffold.trusted_write { VueScaffold::TrustedDevice.create!(user: member, token_digest: 'a' * 64, name: 'Firefox on Linux', last_used_at: Time.now, last_used_ip: '192.0.2.10') }
    theirs = VueScaffold.trusted_write { VueScaffold::TrustedDevice.create!(user: data.admin, token_digest: 'b' * 64, name: 'Safari on iPhone', last_used_at: Time.now, last_used_ip: '198.51.100.7') }
    assert_equal 'security.sessions', VueScaffold::TrustedDevice.vs_config.dig(:menu, :parent)
    as(data.admin)
    assert_equal [ mine.id, theirs.id ].sort, items(scaffold(:get, '/en/trusted_devices')).map { |item| item['id'] }.sort
    assert_equal [ theirs.id ], items(scaffold(:get, '/en/trusted_devices', { _searching_: { text: 'iphone' }.to_json })).map { |item| item['id'] }
    assert_equal [ mine.id ], items(scaffold(:get, '/en/trusted_devices', { _searching_: { text: '192.0.2' }.to_json })).map { |item| item['id'] }
    assert_equal 200, scaffold(:delete, "/en/trusted_devices/#{mine.id}").status
    assert_not VueScaffold::TrustedDevice.exists?(mine.id)
    as(member)
    assert_empty items(scaffold(:get, '/en/trusted_devices'))
  end
end

