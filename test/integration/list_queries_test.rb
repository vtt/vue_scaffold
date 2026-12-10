require 'test_helper'

# A list page asks the same number of queries for 5 rows as for 15: its
# rows' linked records (polymorphic ones too, and those their labels name)
# preloaded, the permissions' parent-group check worked out for the page.
class ListQueriesTest < ScaffoldTestCase
  def queries(path)
    sql = []
    counting = ->(*, payload) { sql << payload[:sql] unless payload[:name] == 'SCHEMA' || payload[:cached] }
    scaffold(:get, path, { _pagination_: { page: 1, size: 100 }.to_json }) # (warm: the rules' cached lookups)
    ActiveRecord::Base.connection.clear_query_cache
    ActiveSupport::Notifications.subscribed(counting, 'sql.active_record') { scaffold(:get, path, { _pagination_: { page: 1, size: 100 }.to_json }) }
    sql.size
  end

  def grow(count)
    count.times do
      project = Project.create!(name: "Project #{SecureRandom.hex(3)}")
      Task.create!(project: project, name: 'Task')
      VueScaffold::Comment.create!(commentable: project, user: data.admin, text: 'a note')
      group = VueScaffold::Group.create!(name: "Team #{SecureRandom.hex(3)}", parent: data[:top], enabled: true)
      group.permissions.create!(name: 'read', item: project, permissible_self: true, permissible_descendants: true, enabled: true) # (beyond its parent's: flagged)
    end
  end

  test "the same queries for a page of 5 more rows as of 15 more: Permissions, Comments" do
    sign_in(data.admin)
    grow(5)
    few = %w[/en/permissions /en/comments].to_h { |path| [ path, queries(path) ] }
    grow(10)
    many = %w[/en/permissions /en/comments].to_h { |path| [ path, queries(path) ] }
    assert_equal few, many
  end
end
