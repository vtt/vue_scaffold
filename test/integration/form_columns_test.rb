require 'test_helper'

# A model narrowing a form to the record and the nested list it's in
# (vs_form_columns): the form shows those columns alone, and its save takes
# no other (a column left out keeps its value, whatever is sent).
class FormColumnsTest < ScaffoldTestCase
  setup do
    Project.define_singleton_method(:vs_form_columns) { |action, columns, record:, nesting:| record&.name == 'Name only' ? %w[name] : columns }
  end

  teardown { Project.singleton_class.send(:remove_method, :vs_form_columns) }

  test 'the form shows the columns the model gives for the record; a save takes no other' do
    sign_in(data.admin)
    project = data[:project]
    all = scaffold(:get, "/en/projects/#{project.id}/edit").body.dig('_panel_', 'components').map { |c| c['column'] }
    assert_includes all, 'description'
    VueScaffold::Replication::WriteCheck.unchecked { project.update_columns(name: 'Name only', description: 'kept') } # (a fixture)
    assert_equal %w[name], scaffold(:get, "/en/projects/#{project.id}/edit").body.dig('_panel_', 'components').map { |c| c['column'] }
    assert_equal 200, scaffold(:put, "/en/projects/#{project.id}", { name: 'Renamed', description: 'sent anyway', lock_version: project.reload.lock_version }).status
    assert_equal [ 'Renamed', 'kept' ], project.reload.values_at(:name, :description)
  end
end
