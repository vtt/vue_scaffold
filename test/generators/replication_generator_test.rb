require 'test_helper'
require 'rails/generators/test_case'
require 'generators/vue_scaffold/replication/replication_generator'

class ReplicationGeneratorTest < Rails::Generators::TestCase
  tests VueScaffold::Generators::ReplicationGenerator
  destination Rails.root.join('tmp/generators/replication')

  setup { prepare_destination }

  def write(path, content)
    file = File.join(destination_root, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, content)
  end

  test 'the example, the ignored real file, the tests\' write check, the Capfile line after capistrano/deploy; run again: nothing twice' do
    write 'Capfile', %(require "capistrano/setup"\nrequire "capistrano/deploy"\nrequire "capistrano/bundler"\n)
    write '.gitignore', "/log/*\n"
    write 'test/test_helper.rb', "require 'rails/test_help'\n"
    2.times { run_generator }
    assert_file('test/test_helper.rb') { |helper| assert_equal 1, helper.scan('VueScaffold::Replication::WriteCheck.enable!').size }
    assert_file 'config/replication.yml.example' do |example|
      assert_no_match(/^\s*#?\s*unique_after_the_fact:/, example, 'the table lists are the code\'s now')
      assert_match(/vs_unique_after_the_fact/, example)
    end
    assert_file 'config/replication.yml.example', /password: <%= Rails\.application\.credentials\.replication_password %>/
    assert_file 'Capfile' do |capfile|
      assert_match %r{require "capistrano/deploy"\nrequire "vue_scaffold/capistrano"}, capfile
      assert_equal 1, capfile.scan('vue_scaffold/capistrano').size
    end
    assert_file('.gitignore') { |ignore| assert_equal 1, ignore.scan(%r{^/config/replication\.yml$}).size }
  end

  test 'no Capfile: the example only' do
    output = run_generator
    assert_file 'config/replication.yml.example'
    assert_no_file 'Capfile'
    assert_match(/no Capfile/, output)
  end

  test 'the Capistrano tasks load (syntax) without Rails' do
    %w[mesh replicator].each do |name|
      path = File.expand_path("../../lib/vue_scaffold/capistrano/#{name}.cap", __dir__)
      assert RubyVM::InstructionSequence.compile_file(path)
    end
  end
end
