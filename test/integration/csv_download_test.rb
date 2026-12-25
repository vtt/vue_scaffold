require 'test_helper'
require 'csv'

# The list as a spreadsheet (list: { csv: true }; Handler::CsvDownload):
# off unless the model asks for it; the rows the person may read, searched
# and sorted as their list is, every page; the columns they see, in their
# order; values as shown; an audit entry of who downloaded what.
class CsvDownloadTest < ScaffoldTestCase
  def with_projects_config(extra)
    original = Project.method(:vs_config)
    Project.define_singleton_method(:vs_config) { original.call.deep_merge(extra) }
    VueScaffold::Model.clear_configs
    yield
  ensure
    Project.singleton_class.send(:remove_method, :vs_config)
    Project.define_singleton_method(:vs_config, original)
    VueScaffold::Model.clear_configs
  end

  def downloading(&) = with_projects_config(list: { csv: true }, &)

  # the file as rows (its header first), its byte order mark checked and gone
  def download(params = {})
    get '/en/projects/download_csv', params: params.transform_values { |value| value.is_a?(String) ? value : value.to_json }
    assert_response :ok
    assert_equal 'text/csv; charset=utf-8', response.headers['Content-Type']
    assert_match(/attachment; filename="projects-\d{8}-\d{6}(-first-\d+)?\.csv"/, response.headers['Content-Disposition'])
    body = response.body.dup.force_encoding('UTF-8')
    assert body.start_with?("\uFEFF")
    CSV.parse(body.delete_prefix("\uFEFF"))
  end

  test 'off unless the model asks for it: no action, no menu entry' do
    sign_in(data.admin)
    assert_not Project.vs_normalized_config['actions'].key?('download_csv')
    get '/en/projects/download_csv'
    assert_response :not_found
  end

  test "the whole list, every page, in the list's columns labelled as on the screen, values as shown" do
    downloading do
      sign_in(data.admin)
      config = scaffold(:get, '/en/projects').body.dig('_scaffold_', 'config')
      assert_equal({ 'type' => 'collection', 'download' => true, 'list_state' => true, 'label' => 'Download CSV' },
                   config['actions']['download_csv'].slice('type', 'download', 'list_state', 'label'))
      data[:project].update!(budget: 1250, starts_on: Date.new(2027, 1, 4), active: true)
      27.times { |n| Project.create!(name: "Extra #{n.to_s.rjust(2, '0')}") } # (more than a page)
      rows = download(_sorting_: { '_order_' => [ 'name' ], 'name' => 'sort-down' })
      header = rows.shift
      assert_equal [ 'Name', 'Budget', 'Starts on', 'Active', 'Tasks' ], header.first(5)
      assert_equal Project.count, rows.size
      apollo = rows.find { |row| row[0] == 'Apollo' }
      assert_equal [ 'Apollo', '1250', '2027-01-04', 'true', '1' ], apollo.first(5) # (its tasks: a count, as the list shows)
      assert_equal rows.map(&:first).sort, rows.map(&:first)                      # (sorted as asked)
      assert_equal 405, scaffold(:get, '/en/projects/download_csv').status          # (a file: over HTTP)
    end
  end

  test 'searched as the list is: its text, its columns; and the audit entry says who, how searched, how many' do
    downloading do
      sign_in(data.admin)
      Project.create!(name: 'Apollo 2')
      rows = download(_searching_: { 'text' => 'apollo', 'columns' => {} })
      assert_equal [ 'Apollo', 'Apollo 2' ], rows.drop(1).map(&:first).sort
      rows = download(_searching_: { 'text' => '', 'columns' => { 'name' => { 'operator' => 'eq', 'value1' => 'Gemini', 'value2' => '' } } })
      assert_equal [ 'Gemini' ], rows.drop(1).map(&:first)
      audit = VueScaffold::Audit.where(item_type: 'Project', message: 'csv_downloaded_searched').where("meta->>'search' LIKE '%Gemini%'").sole
      assert_equal [ 'security', 'admin', 1 ], [ audit.event, audit.operator, audit.meta['rows'] ]
      assert_equal({ 'columns' => { 'name' => { 'operator' => 'eq', 'value1' => 'Gemini', 'value2' => '' } } }, JSON.parse(audit.meta['search']))
      download
      assert_equal Project.count, VueScaffold::Audit.where(item_type: 'Project', message: 'csv_downloaded').last.meta['rows']
    end
  end

  test 'only the rows the person may read, as their list: a member, their project alone' do
    downloading do
      sign_in(data.member)
      assert_equal [ 'Apollo' ], download.drop(1).map(&:first)
    end
  end

  test 'read is all it takes, whatever the config names: not the backup\'s serialize' do
    with_projects_config(list: { csv: true }, actions: { download_csv: { permission: 'serialize', label: 'Spreadsheet' } }) do
      assert_equal [ 'read', 'Spreadsheet' ], Project.vs_normalized_config['actions']['download_csv'].values_at('permission', 'label')
      sign_in(data.member) # (reads Apollo; no serialize grant)
      assert_equal [ 'Apollo' ], download.drop(1).map(&:first)
    end
  end

  test 'the columns the person sees, in their order: those they hid left out' do
    downloading do
      sign_in(data.admin)
      scaffold(:put, '/en/projects/preferences', { hidden_columns: %w[budget tasks] })
      scaffold(:put, '/en/projects/preferences', { column_order: %w[active name] })
      assert_equal [ 'Active', 'Name', 'Starts on' ], download.first.first(3)
      assert_not_includes download.first, 'Budget'
    end
  end

  test 'the columns the model lets it hold (csv: [ ... ]): those alone, in the order the person sees them' do
    with_projects_config(list: { csv: [ :active, :name, :budget ] }) do
      sign_in(data.admin)
      assert Project.vs_normalized_config['actions'].key?('download_csv')
      assert_equal [ 'Name', 'Budget', 'Active' ], download.first                    # (not Starts on, Tasks, Notes, Audits...)
      scaffold(:put, '/en/projects/preferences', { hidden_columns: %w[budget] })
      scaffold(:put, '/en/projects/preferences', { column_order: %w[active name] })
      assert_equal [ 'Active', 'Name' ], download.first
    end
  end

  test "a cell a spreadsheet would take for a formula is quoted; at most the limit's rows, the name says so" do
    downloading do
      sign_in(data.admin)
      Project.create!(name: '=HYPERLINK("http://example.org")')
      data[:other_project].update!(budget: -40)
      rows = download.drop(1)
      assert_includes rows.map(&:first), %('=HYPERLINK("http://example.org"))
      assert_equal '-40', rows.find { |row| row[0] == 'Gemini' }[1] # (a negative number: as it is)
      limit = VueScaffold.config.csv_download_limit
      VueScaffold.config.csv_download_limit = 2
      rows = download
      assert_match(/-first-2\.csv"/, response.headers['Content-Disposition'])
      assert_equal 2, rows.size - 1
    ensure
      VueScaffold.config.csv_download_limit = limit
    end
  end
end
