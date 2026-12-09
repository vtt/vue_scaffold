require 'test_helper'
# Every search column of every scaffold, with every operator the client
# offers for it (and the text search), runs without an error.
class SearchSweepTest < ScaffoldTestCase
  OPS = { 'checkbox' => %w[equals not_equals], 'select' => %w[equals not_equals], 'number' => %w[between eq gt gte lt lte],
          'date' => %w[between eq gt lt], 'datetime' => %w[between eq gt lt], 'time' => %w[between eq gt], 'duration' => %w[between eq gt],
          'count' => %w[between eq gt gte lt lte contains not_contains begins_with ends_with equals] }.freeze
  VALUES = { 'checkbox' => 'true', 'number' => '1', 'count' => '1', 'date' => '2026-01-01', 'datetime' => '2026-01-01T00:00', 'time' => '12:00', 'duration' => '60' }.freeze

  test 'every search column and operator runs' do
    sign_in(data.admin)
    failures = []
    VueScaffold::Paths.registry.values.sort_by(&:name).each do |model|
      next if model.vs_http_only?('index')
      path = model.vs_collection_path(locale: 'en')
      config = model.vs_normalized_config
      ok = scaffold(:get, path)
      next unless ok.status == 200
      (config['search']['columns'] + config['search']['optional_columns']).uniq.each do |col|
        ui = config['columns'][col]['search_ui'].to_s
        ops = OPS[ui] || %w[contains not_contains begins_with ends_with equals]
        ops += %w[is_null is_not_null] unless config['columns'][col]['required']
        value = ui == 'select' ? (config['columns'][col].dig('options', 'select') || {}).keys.first.to_s : (VALUES[ui] || 'a')
        ops.each do |op|
          begin
            r = ActiveRecord::Base.transaction(requires_new: true) { scaffold(:get, path, { _searching_: { columns: { col => { operator: op, value1: value, value2: value } }, text: '' } }) }
            failures << "#{model.name}.#{col} [#{ui}] #{op}: #{r.status}" unless r.status == 200
          rescue => e
            failures << "#{model.name}.#{col} [#{ui}] #{op}: #{e.class.name.split('::').last} #{e.message[/ERROR:\s+([^\n]+)/, 1] || e.message[0, 80]}"
          end
        end
      end
      begin
        r = ActiveRecord::Base.transaction(requires_new: true) { scaffold(:get, path, { _searching_: { columns: {}, text: 'a' } }) }
        failures << "#{model.name} text search: #{r.status}" unless r.status == 200
      rescue => e
        failures << "#{model.name} text search: #{e.message[/ERROR:\s+([^\n]+)/, 1] || e.message[0, 80]}"
      end
    end
    assert_empty failures, failures.join("\n")
  end
end
