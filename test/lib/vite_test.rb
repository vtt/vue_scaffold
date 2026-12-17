require 'test_helper'
require 'vue_scaffold/vite'

# VueScaffold::Vite (an app's config/vite.rb): the gem's path for Vite, its
# client watched for vite_ruby's autoBuild
class VueScaffoldViteTest < ActiveSupport::TestCase
  FakeVite = Struct.new(:env, :config)
  FakeConfig = Struct.new(:watch_additional_paths)

  test "passes the gem's path and watches its client, once" do
    vite = FakeVite.new({}, FakeConfig.new([ 'app/components/**/*' ]))
    2.times { VueScaffold::Vite.configure(vite) }
    root = File.expand_path('../..', __dir__)
    assert_equal root, vite.env['VUE_SCAFFOLD_PATH']
    assert File.exist?(File.join(vite.env['VUE_SCAFFOLD_PATH'], 'vite-plugin.mjs'))
    assert_equal [ 'app/components/**/*', "#{root}/frontend/**/*", "#{root}/package.json", "#{root}/vite-plugin.mjs" ], vite.config.watch_additional_paths
  end
end
