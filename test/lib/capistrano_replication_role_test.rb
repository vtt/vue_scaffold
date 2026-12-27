require 'test_helper'
require 'tmpdir'
require 'vue_scaffold/capistrano/replication_role'

# The role the Capistrano tasks put in pg_hba.conf and create for a copy:
# the app's config.replication_role, read from its initializers (apps
# sharing a PostgreSQL server each have their own), else vs_peer; one that
# can't be read without running Ruby stops the task, never a guess
class CapistranoReplicationRoleTest < ActiveSupport::TestCase
  R = VueScaffold::CapistranoReplicationRole

  def app(files)
    Dir.mktmpdir do |root|
      files.each do |name, text|
        path = File.join(root, 'config', 'initializers', name)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, text)
      end
      yield root
    end
  end

  test "the app's own role, as its initializer sets it" do
    app('vue_scaffold.rb' => "VueScaffold.configure do |config|\n  config.site_name = 'VPN'\nend\nVueScaffold.config.replication_role = 'vpn_peer' # (outside to_prepare)\n") do |root|
      assert_equal 'vpn_peer', R.from_app(root)
    end
    app('vue_scaffold.rb' => %(  config.replication_role = "shop_peer"\n)) { |root| assert_equal 'shop_peer', R.from_app(root) }
  end

  test 'none set, or only in a comment: vs_peer' do
    app('vue_scaffold.rb' => "VueScaffold.configure { |config| config.site_name = 'x' }\n  # config.replication_role = 'old_peer'\n") do |root|
      assert_equal 'vs_peer', R.from_app(root)
    end
    app({}) { |root| assert_equal 'vs_peer', R.from_app(root) }
  end

  test 'not a plain string, two different ones, or not an identifier: stops, saying how to set it' do
    app('vue_scaffold.rb' => "config.replication_role = ENV.fetch('PEER_ROLE')\n") do |root|
      assert_match(/set :vs_replication_role/, assert_raises(R::Unknown) { R.from_app(root) }.message)
    end
    app('a.rb' => "config.replication_role = 'one_peer'\n", 'b.rb' => "config.replication_role = 'two_peer'\n") do |root|
      assert_match(/two initializers/, assert_raises(R::Unknown) { R.from_app(root) }.message)
    end
    app('vue_scaffold.rb' => "config.replication_role = 'Bad-Role'\n") do |root|
      assert_match(/plain PostgreSQL identifier/, assert_raises(R::Unknown) { R.from_app(root) }.message)
    end
    assert_raises(R::Unknown) { R.check!("x'; DROP ROLE postgres; --") }
    assert_equal 'vpn_peer', R.check!('vpn_peer')
  end
end
