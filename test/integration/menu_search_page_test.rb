require 'test_helper'

# A searched menu entry (its link 'Project?name=Gemini'), opened as the
# client does (its URL, the search in it): the list comes back searched,
# with that search as its state (shown in the search panel, Reset clears
# it); the list's own later requests send their own search, which wins.
# Typed on the Menus screen, in the Link.
class MenuSearchPageTest < ScaffoldTestCase
  def open(url)
    path, query = url.split('?', 2)
    scaffold(:get, path, Rack::Utils.parse_query(query.to_s))
  end

  def names(result) = items(result).map { |item| item.dig('name', 'value') }.sort

  test 'opened searched; its state the search; a later request with its own search (Reset) wins' do
    entry = VueScaffold::Menu.unscoped.find_by!(name: 'work.projects')
    entry.update!(link: 'Project?name=Gemini')
    as(data.admin)
    result = open(entry.reload.url)
    assert_equal %w[Gemini], names(result)
    assert_equal({ 'operator' => 'eq', 'value1' => 'Gemini' }, result.body.dig('_scaffold_', 'searching', 'columns', 'name').slice('operator', 'value1'))
    path, query = entry.url.split('?', 2)
    reset = scaffold(:get, path, Rack::Utils.parse_query(query).merge('_searching_' => { columns: {}, text: '' }.to_json))
    assert_equal %w[Apollo Gemini], names(reset)
  end

  test 'the Menus screen: a search typed in the Link opens searched; one that is not a search refused' do
    as(data.admin)
    entry = VueScaffold::Menu.unscoped.find_by!(name: 'work.projects')
    result = scaffold(:put, VueScaffold::Menu.vs_member_path(id: entry.id), { 'link' => 'Project?name=Apollo', 'lock_version' => entry.lock_version })
    assert_equal 200, result.status, result.body.to_json[0, 300]
    assert_equal %w[Apollo], names(open(entry.reload.url))
    refused = scaffold(:put, VueScaffold::Menu.vs_member_path(id: entry.id), { 'link' => 'Project?name[]=a', 'lock_version' => entry.reload.lock_version })
    assert_equal 'Project?name=Apollo', entry.reload.link, refused.body.to_json[0, 200]
  end
end
