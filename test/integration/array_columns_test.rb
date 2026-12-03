require 'test_helper'

# Array columns (PostgreSQL arrays, Task#labels): edited with a list editor
# (one field per item), saved as a list. Blank items are dropped and a single
# string is a list of one; text never reaches the database as an array literal.
class ArrayColumnsTest < ScaffoldTestCase
  def task = data[:task]
  def save(labels) = scaffold(:put, "/en/tasks/#{task.id}", { labels: labels, lock_version: task.reload.lock_version })

  test 'the form shows an array column as a list editor of text items' do
    sign_in(data.admin)
    field = scaffold(:get, "/en/tasks/#{task.id}/edit").body.dig('_panel_', 'components').find { |c| c['column'] == 'labels' }
    assert_equal [ 'array', [ 'urgent' ], 'string' ], [ field['ui'], field['value'], field.dig('options', 'array_of') ]
    config = scaffold(:get, '/en/tasks').body.dig('_scaffold_', 'config', 'columns', 'labels')
    assert_equal [ 'array', 'array' ], [ config['ui'], config['search_ui'] ] # list cells as tags; searched by item, or as text
  end

  test 'saves the list, without blank items' do
    sign_in(data.admin)
    assert_equal 200, save([ 'urgent', ' review ', '', '  ' ]).status
    assert_equal [ 'urgent', 'review' ], task.reload.labels
    assert_equal 200, save([]).status
    assert_equal [], task.reload.labels
  end

  test 'a single string is a list of one, never read as an array literal' do
    sign_in(data.admin)
    save('urgent')
    assert_equal [ 'urgent' ], task.reload.labels # it saved [] before
    save('urgent, review')
    assert_equal [ 'urgent, review' ], task.reload.labels # it saved ["rgent"] before
    save('{a,b}')
    assert_equal [ '{a,b}' ], task.reload.labels
  end

  test 'a new record takes the list too' do
    sign_in(data.admin)
    result = scaffold(:post, '/en/tasks', { project_id: data[:project].id, name: 'Paint', labels: [ 'outside', '' ] })
    assert_equal 201, result.status
    assert_equal [ 'outside' ], Task.find_by!(name: 'Paint').labels
  end
end
