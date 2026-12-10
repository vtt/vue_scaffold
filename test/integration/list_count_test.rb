require 'test_helper'

# A list's "1-25 of N" counted no further than config.list_count_limit rows
# past the page shown: exact under it; more, "at least" (estimated: the
# last page unknown, N+ said); the last page asked for, or a page past the
# end, counted exactly.
class ListCountTest < ScaffoldTestCase
  setup do
    sign_in(data.admin)
    %w[Ceres Deimos Europa Fobos Ganymede Hyperion].each { |name| Project.create!(name: name) } # (and Apollo, Gemini: eight)
    @limit = VueScaffold.config.list_count_limit
  end

  teardown { VueScaffold.config.list_count_limit = @limit }

  def page(number, size = 2) = scaffold(:get, '/en/projects', { _pagination_: { page: number, size: size }.to_json })
  def pagination(result) = result.body.dig('_scaffold_', 'pagination')

  test 'under the limit: exact' do
    VueScaffold.config.list_count_limit = 100
    assert_equal [ 8, nil ], pagination(page(1)).values_at('total', 'estimated')
  end

  test 'over it: at least the page and the limit past it, said so; further pages count on from theirs' do
    VueScaffold.config.list_count_limit = 3
    first = page(1)
    assert_equal [ 3, true ], pagination(first).values_at('total', 'estimated')
    assert_match '1-2 of 3+', first.status_text
    assert_equal [ 5, true ], pagination(page(2)).values_at('total', 'estimated')  # (2 before it, 3 counted on)
    assert_equal [ 7, true ], pagination(page(3)).values_at('total', 'estimated')  # (4 before it, 4 left: still more than the limit)
    assert_equal [ 8, nil ], pagination(page(4)).values_at('total', 'estimated')   # (6 before it, the 2 left: exact)
  end

  test 'the last page asked for, or a page past the end: counted exactly' do
    VueScaffold.config.list_count_limit = 3
    last = pagination(page(-1))
    assert_equal [ 8, nil, 4 ], last.values_at('total', 'estimated', 'page')
    past = pagination(page(40))
    assert_equal [ 8, 4 ], past.values_at('total', 'page')
  end
end
