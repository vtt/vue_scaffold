require 'test_helper'

# A custom action models share: its action_<name> in a module that each
# model's ScaffoldActions includes. Declared, it's called like the model's
# own; undeclared, it answers 404 as any other method.
class SharedActionsTest < ScaffoldTestCase
  module Pinging
    def action_ping
      @json['_message_'] = { label: 'Ping', text: @record.to_label }
      respond(@json, :ok)
    end
  end

  setup do
    @original = Gadget.method(:vs_config)
    original = @original
    Gadget.define_singleton_method(:vs_config) { (original.call || {}).deep_merge(actions: { ping: { type: :member, permission: 'read', label: 'Ping' } }) }
    Gadget.const_set(:ScaffoldActions, Module.new { include SharedActionsTest::Pinging })
    VueScaffold::Model.clear_configs
  end

  teardown do
    Gadget.define_singleton_method(:vs_config, @original)
    Gadget.send(:remove_const, :ScaffoldActions)
    VueScaffold::Model.clear_configs
  end

  test 'a declared action from an included module is called' do
    gadget = Gadget.create!(name: 'Widget')
    sign_in(data.admin)
    assert_includes VueScaffold::Paths.custom_actions(Gadget), 'ping'
    result = scaffold(:post, "/en/gadgets/#{gadget.id}/ping")
    assert_equal [ 200, 'Widget' ], [ result.status, result.body.dig('_message_', 'text') ]
  end

  test 'undeclared, it answers 404' do
    Gadget.define_singleton_method(:vs_config, @original)
    VueScaffold::Model.clear_configs
    gadget = Gadget.create!(name: 'Widget')
    sign_in(data.admin)
    assert_equal 404, scaffold(:post, "/en/gadgets/#{gadget.id}/ping").status
  end
end
