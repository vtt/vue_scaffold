require 'test_helper'

# Date, time and date-time columns: each its own picker in forms and search,
# and date-time searches read in the browser's time zone (sent with each
# request), so 3 pm means 3 pm where the user is.
class DateTimeColumnsTest < ScaffoldTestCase
  def search(by, operator, value1, value2 = nil, time_zone: nil)
    params = { _searching_: { text: '', columns: { by => { 'operator' => operator, 'value1' => value1, 'value2' => value2 }.compact } } }
    items(scaffold(:get, '/en/tasks', params, time_zone: time_zone)).map { |i| i['id'] }
  end

  test 'a date column gets the date picker, a timestamp the date-time one, in forms, lists and search' do
    sign_in(data.admin)
    projects = scaffold(:get, '/en/projects').body.dig('_scaffold_', 'config', 'columns')
    assert_equal %w[date date vs-datetime], projects['starts_on'].values_at('ui', 'search_ui', 'css_class')
    tasks = scaffold(:get, '/en/tasks').body.dig('_scaffold_', 'config', 'columns')
    assert_equal %w[datetime datetime], tasks['due_at'].values_at('ui', 'search_ui')
    form = scaffold(:get, "/en/projects/#{data[:project].id}/edit").body.dig('_panel_', 'components').find { |c| c['column'] == 'starts_on' }
    assert_equal 'date', form['ui']
  end

  test "date-time searches are read in the browser's time zone" do
    sign_in(data.admin)
    task = data[:task]
    task.update!(due_at: Time.utc(2026, 12, 24, 21, 30)) # 3:30 pm in Chicago
    assert_equal [ task.id ], search('due_at', 'between', '2026-12-24T15:00', '2026-12-24T16:00', time_zone: 'America/Chicago')
    assert_empty search('due_at', 'between', '2026-12-24T15:00', '2026-12-24T16:00') # the app's zone (UTC): 3-4 pm UTC
    assert_equal [ task.id ], search('due_at', 'between', '2026-12-24T21:00', '2026-12-24T22:00')
    assert_equal [ task.id ], search('due_at', 'eq', '2026-12-24T15:30', time_zone: 'America/Chicago') # to the minute
    assert_empty search('due_at', 'gt', '2026-12-24T22:00', time_zone: 'Nowhere/Invalid') # an unknown zone: the app's (UTC), so after 21:30 UTC
  end

  test 'a date-time saved from the picker is the moment the browser sent' do
    sign_in(data.admin)
    task = data[:task]
    scaffold(:put, "/en/tasks/#{task.id}", { due_at: '2026-12-25T15:15:00.000Z', lock_version: task.reload.lock_version })
    assert_equal Time.utc(2026, 12, 25, 15, 15), task.reload.due_at
    scaffold(:put, "/en/projects/#{data[:project].id}", { starts_on: '2026-12-24', lock_version: data[:project].reload.lock_version })
    assert_equal Date.new(2026, 12, 24), data[:project].reload.starts_on
  end
end
