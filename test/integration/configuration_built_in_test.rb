require 'test_helper'

# The gem's own settings (VueScaffold::Models::Configuration::SETTINGS) are
# required: site admins alone see and change them, and nobody deletes or
# renames them, site admins included.
class ConfigurationBuiltInTest < ScaffoldTestCase
  def key_setting = VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_encryption_key')

  test 'nobody deletes or renames them, site admins included; an app setting can be deleted' do
    setting = key_setting
    sign_in(data.admin)
    assert_equal 403, scaffold(:delete, "/en/configurations/#{setting.id}").status   # (no Delete offered: a request made anyway is refused)
    batch = scaffold(:delete, '/en/configurations/0', { _batch_: [ { id: setting.id, lock_version: setting.lock_version, label: setting.name } ] })
    assert_equal 200, batch.status
    assert VueScaffold::Configuration.unscoped.exists?(setting.id)
    assert_not setting.destroy                                                        # (code: refused the same, and said why)
    assert_includes setting.errors.full_messages.to_sentence, "the application's own settings"
    assert_not setting.delete
    assert_not setting.reload.authorized_for?(data.admin, 'delete')                   # (so the screen offers no Delete)
    assert_not setting.update(name: 'something_else')                                 # renamed: gone under its name
    assert_not setting.reload.authorized_column_for?(data.admin, 'update', 'name')
    assert setting.update(value: 'a new key for this site, 32 characters or more')    # its value: yes
    assert VueScaffold::Configuration.unscoped.exists?(name: 'serialization_encryption_key')
    limit = VueScaffold::Configuration.unscoped.find_by!(name: 'serialization_chunk_limit') # (every one of them: the chunk limit too)
    assert_not limit.destroy
    assert_not limit.update(name: 'chunk_limit')
    assert_not limit.reload.update(value: '0')                                        # at least 1 MB
    assert limit.update(value: '256')
    own = VueScaffold::Configuration.create!(name: 'app_greeting', category: 'string', value: 'Hello') # an app's own setting
    assert own.destroy
  end

  test 'others never see them, even with read, update and delete on Configurations' do
    %w[read update delete].each { |name| data[:group].permissions.create!(name: name, item_type: 'VueScaffold::Configuration', permissible_self: true, permissible_descendants: true) }
    bump(data.member)
    sign_in(data.member)
    names = scaffold(:get, '/en/configurations', { _pagination_: { page: 1, size: 100 }.to_json }).body.dig('_scaffold_', 'items').to_a.map { |i| i.dig('name', 'value') }
    assert_empty names & VueScaffold::Models::Configuration::SETTINGS.keys
    assert_includes [ 403, 404 ], scaffold(:get, "/en/configurations/#{key_setting.id}").status
    assert_includes [ 401, 403, 404 ], scaffold(:delete, "/en/configurations/#{key_setting.id}").status
    assert VueScaffold::Configuration.unscoped.exists?(key_setting.id)
  end
end
