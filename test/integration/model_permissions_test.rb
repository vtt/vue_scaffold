require 'test_helper'

# A model's own permissions (vs_config permissions:, and its custom actions'
# that aren't global): offered and granted on that model only (several
# models may share one); the global ones (built in, config.permissions) on
# any. A model declaring a global one stops the app at boot.
class ModelPermissionsTest < ScaffoldTestCase
  # model's vs_config with these permissions, for the block
  def with_permissions(models_names)
    originals = models_names.to_h { |model, _| [ model, model.method(:vs_config) ] }
    models_names.each do |model, names|
      original = originals[model]
      model.define_singleton_method(:vs_config) { (original.call || {}).merge(permissions: names) }
    end
    VueScaffold::Model.clear_configs
    yield
  ensure
    originals.each { |model, original| model.define_singleton_method(:vs_config, original) }
    VueScaffold::Model.clear_configs
  end

  def name_field(params) = scaffold(:get, '/en/permissions/new', { _refresh_: params.to_json }).body.dig('_panel_', 'components').find { |c| c['column'] == 'name' }
  def grant(item_type, name) = VueScaffold::Permission.new(group: data[:group], name: name, item_type: item_type, permissible_self: true)

  test "a model's own permissions are offered with its type only; the global ones always" do
    with_permissions(Project => %w[archive], Task => %w[archive reopen]) do
      sign_in(data.admin)
      global = VueScaffold::Models::Permission.global_names
      assert_equal global, name_field({}).dig('options', 'select').keys                                   # no model: the global ones
      assert_equal (global + %w[archive reopen]).sort, name_field(item_type: { value: 'Project' }).dig('options', 'select').keys.sort # (its tasks' too)
      assert_equal global + %w[archive reopen], name_field(item_type: { value: 'Task' }).dig('options', 'select').keys
      assert_equal global, name_field(item_type: { value: 'Gadget' }).dig('options', 'select').keys
      assert_includes VueScaffold::Models::Permission.names, 'reopen'                                    # (the list's filter: all of them)
      type = scaffold(:get, '/en/permissions/new').body.dig('_panel_', 'components').find { |c| c['column'] == 'item_type' }
      assert_includes type.dig('options', 'dependencies'), 'name'                                        # (choosing a type refreshes the names)
    end
  end

  test "a model's own permission is granted on a model declaring it or a model above it (its grants reach it), never elsewhere or on none" do
    with_permissions(Project => %w[archive], Task => %w[archive reopen]) do
      assert grant('Project', 'archive').valid?
      assert grant('Task', 'archive').valid?                                                            # (shared by two models)
      assert grant('Project', 'reopen').valid?                                                          # (a project's grant reaches its tasks)
      refused = grant('Gadget', 'reopen')
      assert_not refused.valid?
      assert_includes refused.errors[:name].first, 'can be granted on'
      assert_not grant(nil, 'archive').valid?
      assert grant('Gadget', 'read').valid?                                                             # (a global one: anywhere)
    end
  end

  test "a custom action's permission is its model's own unless it's global" do
    with_permissions(Project => []) do
      assert_equal [], VueScaffold::Models::Permission.own_names(Task) # (complete: permission 'update', a global one)
    end
  end

  test 'a model declaring a global permission stops the app at boot, naming it' do
    VueScaffold.config.permissions = %w[publish]
    with_permissions(Project => %w[archive publish read]) do
      error = assert_raises(VueScaffold::ConfigError) { VueScaffold::Model.check_configs! }
      assert_includes error.message, 'Project.vs_config permissions: publish, read are global'
    end
  ensure
    VueScaffold.config.permissions = nil
  end
end
