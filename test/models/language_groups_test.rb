require 'test_helper'

# A new language gets its translators' group: its own language and
# translations to edit, plus the dashboard and the help; under the app's
# "Translation: Administrators" group when there is one.
class LanguageGroupsTest < ActiveSupport::TestCase
  def site(group) = group.permissions.where(item_type: nil).pluck(:name).sort
  def language(code, name) = VueScaffold::Language.create!(code: code, name: name, english_name: name)

  test 'the translators group: its language, the dashboard and help, under Translation: Administrators' do
    admins = VueScaffold::Group.create!(name: 'Translation: Administrators') # every language, as an app's seeds set it up
    %w[create read update delete expunge recover recycle].each { |name| admins.permissions.create!(name: name, item_type: 'VueScaffold::Language', permissible_self: true, permissible_descendants: true) }
    french = language('fr', 'French')
    group = VueScaffold::Group.find_by!(name: 'Translation: French')
    assert_equal admins.id, group.parent_id
    assert_equal %w[dashboard help], site(group)
    assert_equal %w[comment create delete expunge read recover recycle update], group.permissions.where(item_type: 'VueScaffold::Language', item_id: french.id).pluck(:name).sort
    assert_equal [ true, true ], group.permissions.find_by!(name: 'comment').values_at(:permissible_self, :permissible_descendants) # its translations too
    assert_equal %w[dashboard help], site(admins) # (a child never holds more than its parent)
    assert admins.permissions.exists?(name: 'comment', item_type: 'VueScaffold::Language', item_id: nil)
    assert_empty VueScaffold::Delegation.uncovered.select { |g, _| g == group.name }
  end

  test 'without that group, at the top; granting again adds nothing' do
    language('de', 'German')
    group = VueScaffold::Group.find_by!(name: 'Translation: German')
    assert_nil group.parent_id
    assert_no_difference(-> { group.permissions.count }) { group.grant_site_permissions! }
    assert_equal %w[dashboard help], site(group)
  end
end
