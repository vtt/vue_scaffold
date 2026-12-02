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
      assert_equal({ 'panel_popout' => true, 'session_reset_password_enabled' => true, 'site_theme' => 'blue' }, JSON.parse(meta.first['content']))
    end
    VueScaffold::Configuration.find_by!(name: 'panel_popout').update!(value: 'false') # seeded
    get '/en/projects'
    assert_select 'meta[name=vs-settings]' do |meta|
      assert_equal({ 'panel_popout' => false, 'session_reset_password_enabled' => true, 'site_theme' => 'blue' }, JSON.parse(meta.first['content']))
    end
  end

  test 'a change to a client setting is pushed to every open page, with the value' do
    config = VueScaffold::Configuration.find_by!(name: 'panel_popout') # seeded
    assert_broadcast_on(stream, { type: 'settings', settings: { 'panel_popout' => false } }) { config.update!(value: 'no') }
    assert_broadcast_on(stream, { type: 'settings', settings: { 'panel_popout' => true } }) { config.destroy! } # back to the default
    theme = VueScaffold::Configuration.find_by!(name: 'site_theme') # seeded
    assert_broadcast_on(stream, { type: 'settings', settings: { 'site_theme' => 'gold' } }) { theme.update!(value: 'gold') }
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
    assert_match(/Minutes without activity/, descriptions['session_timeout'])
    assert_match(/pop-out windows/, descriptions['panel_popout'])
    assert_nil descriptions['made_up_setting']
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
      assert_equal setting[:description], rows[name].description, name
    end
    assert_equal '30', rows['session_timeout'].value # kept
    assert_equal %w[true 720 8], rows.values_at('panel_popout', 'session_expiry', 'session_password_minimum_length').map(&:value)
    assert rows['site_host'].value.present?                                     # this server's name
    assert_equal "webmaster@#{rows['site_host'].value}", rows['site_email'].value # from the site_host
    assert_no_difference -> { VueScaffold::Configuration.count } do
      VueScaffold::Models::Configuration.seed!(force: true) # nothing more to do
    end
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
