require 'test_helper'

# A form's links as its selects offer them (Handler#foreign_keys_refused?):
# a link set or changed must name a record the person may pick. Links
# (test/dummy) have two parents, a target (a project or a task) and a
# holder (a badge): a member who may create under Apollo used to give a
# link a holder they can't see (placement asks one parent), slipping it into
# another team's view.
class ForeignKeyChoicesTest < ScaffoldTestCase
  setup do
    team = VueScaffold::Group.create!(name: 'Links', enabled: true)
    @linker = VueScaffold::User.create!(login: 'linker', name: 'Linker', email: 'linker@example.org', password: GemData::PASSWORD, enabled: true)
    VueScaffold::Membership.create!(group: team, user: @linker, enabled: true)
    %w[read create update].each { |name| VueScaffold::Permission.create!(group: team, name: name, item: data[:project], permissible_self: false, permissible_descendants: true, enabled: true) }
    @secret = Badge.create!(name: 'Secret badge')
    @shared = Badge.create!(name: 'Shared badge')
    VueScaffold::Permission.create!(group: team, name: 'read', item: @shared, permissible_self: true, permissible_descendants: false, enabled: true)
    keepers = VueScaffold::Group.create!(name: 'Badge keepers', enabled: true)
    @keeper = VueScaffold::User.create!(login: 'keeper', name: 'Keeper', email: 'keeper@example.org', password: GemData::PASSWORD, enabled: true)
    VueScaffold::Membership.create!(group: keepers, user: @keeper, enabled: true)
    VueScaffold::Permission.create!(group: keepers, name: 'read', item: @secret, permissible_self: true, permissible_descendants: true, enabled: true)
  end

  def create_link(name, **fields) = scaffold(:post, '/en/links', { target_type: 'Project', target_id: data[:project].id, name: name }.merge(fields))

  test "a link to a record the person can't see (another parent allowing them) is refused, as one that doesn't exist; never in its team's view" do
    sign_in(@linker)
    refused = create_link('injected', holder_type: 'Badge', holder_id: @secret.id)
    assert_equal 406, refused.status
    assert_equal [ 'is not included in the list' ], refused.body.dig('errors', 'holder')
    assert_not Link.exists?(name: 'injected')
    missing = create_link('nowhere', holder_type: 'Badge', holder_id: SecureRandom.uuid)
    assert_equal [ 406, refused.body['errors'] ], [ missing.status, missing.body['errors'] ] # (the same: nothing told apart)
    assert_not Link.authorized_query(@keeper).exists?(name: 'injected')
  end

  test 'a type the link never declares is refused; one it does, a record they may read, is taken; the target a parent they create under, not read' do
    sign_in(@linker)
    assert_equal 406, create_link('odd type', holder_type: 'Project', holder_id: data[:project].id).status # (holders are badges)
    fine = create_link('fine', holder_type: 'Badge', holder_id: @shared.id)
    assert_equal 201, fine.status, fine.body['errors'].inspect
    assert_equal @shared, Link.find_by!(name: 'fine').holder
  end

  test 'an update that moves a link to such a record is refused; one leaving an unreachable link as it is goes through' do
    link = Link.create!(target: data[:project], name: 'mine')
    sign_in(@linker)
    assert_equal 406, scaffold(:put, "/en/links/#{link.id}", { holder_type: 'Badge', holder_id: @secret.id }).status
    assert_nil link.reload.holder_id
    Link.where(id: link.id).update_all(holder_type: 'Badge', holder_id: @secret.id) # (set by someone who could)
    assert_equal 200, scaffold(:put, "/en/links/#{link.id}", { name: 'renamed', holder_type: 'Badge', holder_id: @secret.id }).status
    assert_equal [ 'renamed', @secret.id ], link.reload.values_at(:name, :holder_id)
  end

  test 'a site admin picks anything; a nested list takes its parent row' do
    sign_in(data.admin)
    assert_equal 201, create_link('by admin', holder_type: 'Badge', holder_id: @secret.id).status
    VueScaffold::Permission.find_by!(group: VueScaffold::Group.find_by!(name: 'Links'), name: 'read', item: data[:project]).update!(permissible_self: true) # (its nested list: the project read too)
    bump(@linker)
    sign_in(@linker)
    nested = scaffold(:post, '/en/links', { target_type: 'Project', target_id: data[:project].id, name: 'nested',
                                             _nesting_: { parent: 'Project', parent_id: data[:project].id, association: 'links' }.to_json })
    assert_equal 201, nested.status, nested.body['errors'].inspect
  end
end
