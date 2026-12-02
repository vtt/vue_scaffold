require 'test_helper'

class SmokeTest < ScaffoldTestCase
  test 'the dummy app serves its scaffolds' do
    as(data.member)
    assert_equal 200, scaffold(:get, '/en/projects').status
    assert_equal [ data[:project].id ], items(scaffold(:get, '/en/projects')).map { |row| row['id'] }
    assert_equal 401, visit(:get, '/en/projects').status
    as(data.admin)
    assert_equal 2, items(scaffold(:get, '/en/projects')).size
  end
end
