require 'test_helper'

# Settings the browser uses (panel_popout, site_theme) come with the page and are pushed
# to every open page when they change; other settings never leave the server.
# Settings the gem reads are described when they are created.
class ConfigurationClientSettingsTest < ScaffoldTestCase
  include ActionCable::TestHelper

  def stream = VueScaffold::Live::SETTINGS_STREAM

  test 'the page carries the client settings' do
    get '/en/projects'
    assert_select 'meta[name=vs-settings]' do |meta|
      assert_equal({ 'panel_popout' => true, 'session_reset_password_enabled' => true, 'site_theme' => 'blue', 'site_title' => 'Dummy' }, JSON.parse(meta.first['content']))
    end
    VueScaffold::Configuration.find_by!(name: 'panel_popout').update!(value: 'false') # seeded
    get '/en/projects'
    assert_select 'meta[name=vs-settings]' do |meta|
      assert_equal({ 'panel_popout' => false, 'session_reset_password_enabled' => true, 'site_theme' => 'blue', 'site_title' => 'Dummy' }, JSON.parse(meta.first['content']))
    end
  end

  test 'a change to a client setting is pushed to every open page, with the value' do
    config = VueScaffold::Configuration.find_by!(name: 'panel_popout') # seeded
    assert_broadcast_on(stream, { type: 'settings', settings: { 'panel_popout' => false } }) { config.update!(value: 'no') }
    assert_broadcast_on(stream, { type: 'settings', settings: { 'panel_popout' => true } }) { config.destroy! } # back to the default
    theme = VueScaffold::Configuration.find_by!(name: 'site_theme') # seeded
    assert_broadcast_on(stream, { type: 'settings', settings: { 'site_theme' => 'gold' } }) { theme.update!(value: 'gold') }
  end

  test "the site's title: the app's name until set, pushed to open pages when it changes" do
    assert_equal 'Dummy', VueScaffold.site_title # (the app's name)
    setting = VueScaffold::Configuration.find_by!(name: 'site_title')
    assert_broadcast_on(stream, { type: 'settings', settings: { 'site_title' => 'Acme Admin' } }) { setting.update!(value: 'Acme Admin') }
    assert_equal 'Acme Admin', VueScaffold.site_title
    assert_broadcast_on(stream, { type: 'settings', settings: { 'site_title' => 'Dummy' } }) { setting.update!(value: '') } # emptied: the app's name
  end

  test 'other settings are not pushed' do
    assert_no_broadcasts(stream) do
      VueScaffold::Configuration.find_by!(name: 'serialization_encryption_key').update!(value: 'secret') # seeded
      VueScaffold::Configuration.create!(name: 'host_setting', category: 'string', value: 'x')
    end
  end

  test 'settings the gem reads are described when created' do
    VueScaffold::Configuration.int('session_timeout', 120)
    VueScaffold::Configuration.boolean('panel_popout', true)
    VueScaffold::Configuration['made_up_setting', 'x']
    descriptions = VueScaffold::Configuration.unscoped.where(name: %w[session_timeout panel_popout made_up_setting]).pluck(:name, :description).to_h
    assert_equal 'configuration.descriptions.session_timeout', descriptions['session_timeout'] # a translation key
    assert_match(/Minutes without activity/, VueScaffold::Models::Configuration.describe(descriptions['session_timeout']))
    assert_match(/pop-out windows/, VueScaffold::Models::Configuration.describe(descriptions['panel_popout']))
    assert_nil descriptions['made_up_setting']
  end

  test "the gem's settings are described in the reader's language; a description someone wrote stays theirs" do
    locales = I18n.available_locales
    VueScaffold::Language.create!(code: 'vi', name: 'Tiếng Việt', english_name: 'Vietnamese', enabled: true)
    VueScaffold::Language.set_available_locales
    sign_in(data.admin)
    timeout = VueScaffold::Configuration.find_by!(name: 'session_timeout')
    described = ->(locale) { items(scaffold(:get, "/#{locale}/configurations", { _pagination_: { page: 1, size: 100 } })).find { |i| i['id'] == timeout.id }.dig('description', 'value') }
    assert_match(/\AMinutes without activity/, described.('en'))
    assert_match(/\ASố phút không hoạt động/, described.('vi'))
    field = scaffold(:get, "/vi/configurations/#{timeout.id}/edit").body.dig('_panel_', 'components').find { |c| c['column'] == 'description' }
    assert_match(/\ASố phút/, field['value']) # the form shows it translated
    assert_equal 200, scaffold(:put, "/vi/configurations/#{timeout.id}", { description: field['value'], value: '90', lock_version: timeout.lock_version }).status
    assert_equal 'configuration.descriptions.session_timeout', timeout.reload.description # saved unchanged: still the key
    assert_equal 200, scaffold(:put, "/en/configurations/#{timeout.id}", { description: 'Our own words', lock_version: timeout.lock_version }).status
    assert_equal 'Our own words', timeout.reload.description
    assert_equal 'Our own words', described.('vi')
  ensure
    I18n.available_locales = locales
  end

  test "an app's setting with no description shows the translation of its key (configuration.descriptions.<name>)" do
    I18n.backend.store_translations(:en, configuration: { descriptions: { mail_host: 'Host name of the mail server.' } })
    sign_in(data.admin)
    setting = VueScaffold::Configuration.create!(name: 'mail_host', category: 'string', value: 'mx.example.org')
    listed = items(scaffold(:get, '/en/configurations', { _pagination_: { page: 1, size: 100 } })).find { |i| i['id'] == setting.id }
    assert_equal 'Host name of the mail server.', listed.dig('description', 'value')
    field = scaffold(:get, "/en/configurations/#{setting.id}/edit").body.dig('_panel_', 'components').find { |c| c['column'] == 'description' }
    assert_equal 200, scaffold(:put, "/en/configurations/#{setting.id}", { description: field['value'], lock_version: setting.lock_version }).status
    assert_nil setting.reload.description # saved unchanged: still none, still translated
  ensure
    I18n.backend.reload!
  end
end

# The gem seeds its own settings; a host's settings are its own business.
class ConfigurationSeedTest < ActiveSupport::TestCase
  SETTINGS = VueScaffold::Models::Configuration::SETTINGS

  test 'missing gem settings are created with category, default and description; existing values stay' do
    VueScaffold::Configuration.unscoped.where(name: SETTINGS.keys).delete_all
    VueScaffold::Configuration.create!(name: 'session_timeout', category: 'integer', value: '30') # someone's value, no description
    VueScaffold::Models::Configuration.seed!(force: true)
    rows = VueScaffold::Configuration.unscoped.where(name: SETTINGS.keys).index_by(&:name)
    assert_equal SETTINGS.keys.sort, rows.keys.sort
    SETTINGS.each do |name, setting|
      assert_equal setting[:category], rows[name].category, name
      assert_equal setting[:description].to_s, rows[name].description, name # its translation key
    end
    assert_equal '30', rows['session_timeout'].value # kept
    assert_equal %w[true 720 8], rows.values_at('panel_popout', 'session_expiry', 'session_password_minimum_length').map(&:value)
    assert rows['site_host'].value.present?                                     # this server's name
    assert_equal "webmaster@#{rows['site_host'].value}", rows['site_email'].value # from the site_host
    assert_no_difference -> { VueScaffold::Configuration.count } do
      VueScaffold::Models::Configuration.seed!(force: true) # nothing more to do
    end
  end

  test 'a description stored in English before they were translated becomes the key; one someone wrote stays' do
    VueScaffold::Models::Configuration.seed!(force: true)
    VueScaffold::Configuration.unscoped.where(name: 'session_timeout').update_all(description: 'Minutes without activity before a user is signed out (5-480).')
    VueScaffold::Configuration.unscoped.where(name: 'session_expiry').update_all(description: 'Our policy: one working day')
    VueScaffold::Models::Configuration.seed!(force: true)
    rows = VueScaffold::Configuration.unscoped.where(name: %w[session_timeout session_expiry]).pluck(:name, :description).to_h
    assert_equal({ 'session_timeout' => 'configuration.descriptions.session_timeout', 'session_expiry' => 'Our policy: one working day' }, rows)
  end
end

# A subscribed socket streams the settings signals (whoever the user).
class ScaffoldChannelSettingsStreamTest < ActionCable::Channel::TestCase
  tests VueScaffold::ScaffoldChannel

  test 'every socket listens for settings' do
    stub_connection current_user: GemData.build.admin, session_id: 'test'
    subscribe
    assert subscription.confirmed?
    assert_has_stream VueScaffold::Live::SETTINGS_STREAM
  end
end
