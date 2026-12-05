require 'test_helper'

# A model's vs_config is code: one that raises, or doesn't give a Hash, stops
# the app at boot (VueScaffold::Model.check_configs!, run by the engine on
# each to_prepare), naming the model.
class ConfigCheckTest < ActiveSupport::TestCase
  def with_config(body)
    Task.singleton_class.alias_method(:check_test_original, :vs_config)
    Task.define_singleton_method(:vs_config, &body)
    yield
  ensure
    Task.singleton_class.alias_method(:vs_config, :check_test_original)
    Task.singleton_class.remove_method(:check_test_original)
    VueScaffold::Model.clear_configs
  end

  test 'every scaffolded model reads: the app starts' do
    assert_nothing_raised { VueScaffold::Model.check_configs! }
  end

  test 'a vs_config that raises stops it, naming the model and the error' do
    with_config(-> { NoSuchConstant::Here }) do
      error = assert_raises(VueScaffold::ConfigError) { VueScaffold::Model.check_configs! }
      assert_match(/\ATask\.vs_config raised NameError: .*NoSuchConstant/, error.message)
    end
  end

  test 'a vs_config that is not a Hash stops it too' do
    with_config(-> { [ :list ] }) do
      assert_match(/Task\.vs_config must return a Hash/, assert_raises(VueScaffold::ConfigError) { VueScaffold::Model.check_configs! }.message)
    end
  end

  test 'nothing runs on a broken config in the meantime: a save fails loudly, sanitizing never turns off' do
    with_config(-> { raise ArgumentError, 'a typo' }) do
      VueScaffold::Model.clear_configs
      assert_raises(ArgumentError) { Task.create!(project: Project.first || Project.create!(name: 'P'), name: 'x') }
    end
  end
end
