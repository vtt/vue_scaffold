require 'test_helper'

# A model's own actions are callable only when declared (vs_config actions:,
# menu: false for one without a menu entry), and run only by whom their rule
# names (permission: or <name>_authorized_for?): with none, site admins only.
# Nothing is implied. From the final security audit (A3).
class CustomActionRulesTest < ScaffoldTestCase
  ACTIONS = { 'ruleless' => { type: :collection, label: 'No rule' },
              'readers' => { type: :member, permission: 'read', label: 'For readers' },
              'quiet' => { menu: false, permission: 'read' } }.freeze

  setup do
    original = Project.method(:vs_config)
    @restore = -> { Project.define_singleton_method(:vs_config, original) }
    Project.define_singleton_method(:vs_config) { original.call.merge(actions: (original.call[:actions] || {}).merge(ACTIONS)) }
    Project.const_set(:ScaffoldActions, Module.new do
      %w[ruleless readers quiet undeclared].each { |name| define_method("action_#{name}") { respond({ 'ran' => name }, :ok) } }
    end)
    VueScaffold::Model.clear_configs
  end

  teardown do
    Project.send(:remove_const, :ScaffoldActions)
    @restore.call
    VueScaffold::Model.clear_configs
  end

  def menu(result) = result.body.dig('_scaffold_', 'config', 'actions').keys

  test 'an undeclared action method is not an action, for anyone' do
    assert_equal 404, visit(:get, '/en/projects/undeclared').status
    sign_in(data.admin)
    assert_equal 404, scaffold(:get, '/en/projects/undeclared').status
  end

  test 'a declared action naming no rule: site admins only, and only their menu offers it' do
    assert_includes [ 401, 403 ], visit(:get, '/en/projects/ruleless').status
    sign_in(data.member)
    assert_equal 403, scaffold(:get, '/en/projects/ruleless').status
    assert_not_includes menu(scaffold(:get, '/en/projects')), 'ruleless'
    as(data.admin)
    assert_equal 'ruleless', scaffold(:get, '/en/projects/ruleless').body['ran']
    assert_includes menu(scaffold(:get, '/en/projects')), 'ruleless'
  end

  test 'a declared permission decides, on the record' do
    sign_in(data.member)
    assert_equal 'readers', scaffold(:get, "/en/projects/#{data[:project].id}/readers").body['ran']      # their team's project
    assert_not_equal 200, scaffold(:get, "/en/projects/#{data[:other_project].id}/readers").status        # (not theirs)
    assert_includes [ 401, 403 ], visit(:get, "/en/projects/#{data[:project].id}/readers").status       # a visitor: Anonymous holds nothing
  end

  test 'menu: false: callable by its rule, never in a menu' do
    sign_in(data.member)
    assert_equal 'quiet', scaffold(:get, "/en/projects/#{data[:project].id}/quiet").body['ran']
    assert_not_includes menu(scaffold(:get, '/en/projects')), 'quiet'
    as(data.admin)
    assert_not_includes menu(scaffold(:get, '/en/projects')), 'quiet'
  end

  test "the gem's own actions without a menu entry still answer" do
    sign_in(data.member)
    assert_equal 200, scaffold(:get, '/en/users/profile').status
    assert_equal 200, scaffold(:put, '/en/users/language', { code: 'en' }).status
    assert_equal 401, visit(:get, '/en/users/profile').status                   # (a visitor: the login dialog)
  end
end
