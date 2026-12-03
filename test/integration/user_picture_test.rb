require 'test_helper'

# The users' picture (a file column shown as its picture in the list):
# sorted by having one or not, in the database, never reading the files.
class UserPictureTest < ScaffoldTestCase
  PNG = Base64.decode64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==').b

  def logins(direction)
    params = { _sorting_: { '_order_' => [ 'picture' ], 'picture' => direction }.to_json, _pagination_: { page: 1, size: 100 } }
    items(scaffold(:get, '/en/users', params)).map { |i| i.dig('login', 'value') }
  end

  test 'sorted by having a picture or not, in the database' do
    sign_in(data.admin)
    pictured = user('pictured')
    VueScaffold::Attachments.assign(pictured, :picture, { 'filename' => 'me.png', 'bytes' => PNG })
    pictured.save!
    user('plain')
    config = VueScaffold::User.vs_normalized_config.dig('columns', 'picture')
    assert config['sortable']
    queries = []
    counter = ->(*, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { @with_first = logins('sort-up') } # desc: having one first
    assert_equal 'pictured', @with_first.first
    assert_equal 'pictured', logins('sort-down').last # asc: having none first
    assert queries.any? { |sql| sql.include?('picture IS NOT NULL') && sql.include?('ORDER BY') }
    assert_not queries.any? { |sql| sql.match?(/SELECT[^;]*"users"\."picture"[,\s]/) && !sql.include?('IS NOT NULL') } # never the files
  end

  test 'a file column is sorted only by a sort_sql of the app' do
    assert_not Gadget.vs_normalized_config.dig('columns', 'contract', 'sortable')
  end
end
