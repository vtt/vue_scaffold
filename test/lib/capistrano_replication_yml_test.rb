require 'test_helper'
require 'vue_scaffold/capistrano/replication_yml'

# A new node's replication.yml (nodes.cap): the stage file's settings, then
# those of the node it's copied from the stage file doesn't set (alerts,
# say), never that node's identity
class CapistranoReplicationYmlTest < ActiveSupport::TestCase
  STAGE = <<~YML
    # written by cap
    production:
      node: fal1
      address: 10.77.0.2
      password: <%= Rails.application.credentials.replication_password %>
      seeds: ["10.77.0.1"]
      keep: 7d
      jobs: {"owner":"hel1"}
  YML

  SOURCE = <<~YML
    # written by cap
    development:
      node: dev
      alerts: { to: [ dev@example.org ] }
    production:
      node: hel1
      address: 10.77.0.1
      password: <%= Rails.application.credentials.replication_password %>
      seeds: []
      keep: 3d # (the source's own: the stage file's wins)
      # who hears about trouble
      alerts:
        to: [ "ops@example.org" ]
        delay: 30m   # before the first
        level: all
      jobs: { owner: hel1 }
  YML

  def write(source) = VueScaffold::CapistranoReplicationYml.with_inherited(STAGE, source, 'production')

  test "the source's settings the stage file doesn't set, as written there (comments, nesting); never its node, address or seeds" do
    text = write(SOURCE)
    production = YAML.safe_load(text.gsub(/<%=.*?%>/, 'x'))['production']
    assert_equal [ 'fal1', '10.77.0.2', [ '10.77.0.1' ], '7d', { 'owner' => 'hel1' } ], production.values_at('node', 'address', 'seeds', 'keep', 'jobs') # (the stage file's)
    assert_equal({ 'to' => [ 'ops@example.org' ], 'delay' => '30m', 'level' => 'all' }, production['alerts'])            # (the source's: the stage file sets none)
    assert_includes text, '    delay: 30m   # before the first'
    assert_not_includes text, 'dev@example.org'                                                                      # (another environment's: not this one)
    assert_equal 1, text.scan(/^\s+keep:/).size
  end

  test 'nothing to take: the stage file as it is (no source file, an empty one, nothing it lacks)' do
    assert_equal STAGE, write(nil)
    assert_equal STAGE, write('')
    assert_equal STAGE, write("production:\n  node: hel1\n  keep: 3d\n")
    assert_equal STAGE, write("development:\n  alerts: {}\n")
  end
end
