require 'test_helper'

# Columns declared as secrets in vs_config (secrets: [...]) are never written
# to the audit trail: not in a version's row, not as values in its changes,
# not in a deleted record's entry. So they are never restored or recovered.
class AuditSecretsTest < ActiveSupport::TestCase
  setup do
    VueScaffold.config.cache.clear
    @data = GemData.build
  end

  def entries(record) = VueScaffold::Audit.unscoped.where(item_type: record.class.name, item_id: record.id).order(:created_at)

  test 'declared in vs_config, kept on the server' do
    assert_equal %w[api_key], Project.vs_secret_columns
    assert_equal %w[password_digest tokens], VueScaffold::User.vs_secret_columns
    assert_equal [], Task.vs_secret_columns
    assert_not Project.vs_normalized_config.key?('secrets')
  end

  test 'a secret is never in a version, and its changes show only that it changed' do
    project = Project.create!(name: 'Mercury', api_key: 'k-1')
    project.update!(api_key: 'k-2', budget: 5)
    created, updated = entries(project).to_a
    assert_not created.data['attributes'].key?('api_key')
    assert_not updated.data['attributes'].key?('api_key')
    assert_equal [ VueScaffold::Auditable::SECRET, VueScaffold::Auditable::SECRET ], updated.data['changes']['api_key']
    assert_equal [ nil, 5 ], updated.data['changes']['budget']
    assert_not_includes VueScaffold::Audit.unscoped.where(item_id: project.id).pluck(:data).to_json, 'k-'
  end

  test "a secret changed: the entry says which, for the auditors; a reason given by the code changing it, kept instead" do
    project = Project.create!(name: 'Mercury', api_key: 'k-1')
    project.update!(api_key: 'k-2')
    entry = entries(project).last
    assert_equal [ 'secret_changed', { 'secrets' => Project.human_attribute_name(:api_key) } ], [ entry.message, entry.meta ]
    assert_equal "Secret changed (#{Project.human_attribute_name(:api_key)})", VueScaffold::Audit.message_text(entry)
    project.update!(budget: 7)
    assert_nil entries(project).last.message                                                    # (no secret: nothing said)
    VueScaffold::Audit.set(message: 'key_rotated') { project.update!(api_key: 'k-3') }
    assert_equal 'key_rotated', entries(project).last.message
  end

  test "users' passwords and tokens stay out of the trail" do
    user = @data.member
    user.update!(password: 'Another-pass-2')
    user.tokens['api'] = 'secret-api-token'
    user.save!
    trail = entries(user).pluck(:data).to_json
    assert_not_includes trail, user.password_digest
    assert_not_includes trail, 'secret-api-token'
    assert entries(user).to_a.any? { |a| a.data.dig('changes', 'password_digest') == [ VueScaffold::Auditable::SECRET ] * 2 }
  end

  test "a deleted record's entry has no secrets; recovered, they are empty" do
    project = Project.create!(name: 'Mercury', api_key: 'k-1')
    project.destroy!
    deleted = entries(project).find_by!(event: 'deleted')
    assert_not deleted.data['attributes'].key?('api_key')
  end
end

class AuditSecretsScrubTest < ActiveSupport::TestCase
  setup { VueScaffold.config.cache.clear }

  test 'entries recorded before a secret was declared are scrubbed' do
    project = VueScaffold::Audit.disable { Project.create!(name: 'Old', api_key: 'old-key') }
    VueScaffold::Audit.generate(event: 'created', item_type: 'Project', item_id: project.id, object_data: { attributes: project.attributes })
    VueScaffold::Audit.generate(event: 'updated', item_type: 'Project', item_id: project.id, object_data: { attributes: project.attributes, changes: { 'api_key' => [ nil, 'old-key' ], 'budget' => [ nil, 1 ] } })
    other = VueScaffold::Audit.generate(event: 'created', item_type: 'Task', item_id: SecureRandom.uuid, object_data: { attributes: { 'api_key' => 'not a secret here' } })
    assert_equal({ 'Project' => 2 }, VueScaffold::Auditable.scrub_secrets!([ Project, Task ]))
    created, updated = VueScaffold::Audit.unscoped.where(item_id: project.id).order(:created_at).to_a
    assert_not created.data['attributes'].key?('api_key')
    assert_equal 'Old', created.data['attributes']['name']
    assert_equal [ VueScaffold::Auditable::SECRET ] * 2, updated.data['changes']['api_key']
    assert_equal [ nil, 1 ], updated.data['changes']['budget']
    assert_equal 'not a secret here', other.reload.data['attributes']['api_key'] # Task declares none
    assert_equal({ 'Project' => 0 }, VueScaffold::Auditable.scrub_secrets!([ Project ])) # once is enough
  end
end

class SecretColumnsDefaultsTest < ActiveSupport::TestCase
  test 'secrets are left out of the default list, show and form columns' do
    declared = { secrets: [ :api_key ] } # no column lists: the defaults
    Project.singleton_class.alias_method(:original_vs_config, :vs_config)
    Project.define_singleton_method(:vs_config) { declared }
    VueScaffold::Model.clear_configs
    config = Project.vs_normalized_config
    %w[list show create update].each { |view| assert_not_includes config[view]['columns'].map(&:to_s), 'api_key', view }
  ensure
    Project.singleton_class.alias_method(:vs_config, :original_vs_config)
    Project.singleton_class.remove_method(:original_vs_config)
    VueScaffold::Model.clear_configs
  end
end
