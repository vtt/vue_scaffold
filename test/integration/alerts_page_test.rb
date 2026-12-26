require 'test_helper'

# Maintenance > Alerts (the app's own alerts, docs/design/app-alerts.md):
# open while app alerts are configured, so the test configures them, and
# undoes that after. Site admins only; acknowledge
# and clear (an event's) audited; the health URL; d.alerts.
class AlertsPageTest < ScaffoldTestCase
  setup do
    VueScaffold.config.alerts.reset!
    VueScaffold.config.alerts.kind :disk, level: :critical
    VueScaffold::Alerts.write('disk:/var', '95% full', check: 'disk', now: 2.hours.ago)
    VueScaffold::Alerts.write('import_failed:1', 'Import of a.csv failed', now: 1.hour.ago)
    VueScaffold::Alerts.write('note', 'for the record', level: :info, now: 3.hours.ago)
    VueScaffold::Alerts.write('old', 'long gone', now: 5.hours.ago)
    VueScaffold::Alerts.clear!('old', now: 4.hours.ago)
  end

  teardown { VueScaffold.config.alerts.reset! }

  def alert(key) = VueScaffold::Alert.unscoped.find(VueScaffold::Alerts.id_for(key))
  def row(items, message) = items.find { |item| item.dig('message', 'value') == message }

  test 'a site admin sees them: on first, the most serious first; acknowledge and clear offered where they apply' do
    as(data.admin)
    list = items(scaffold(:get, '/en/alerts'))
    assert_equal [ '95% full', 'Import of a.csv failed', 'for the record', 'long gone' ], list.map { |item| item.dig('message', 'value') }
    assert_equal [ 'On', 'is-danger' ], row(list, '95% full')['state'].values_at('value', 'style')
    assert_equal [ 'critical', 'is-danger' ], row(list, '95% full')['level'].values_at('value', 'style')
    assert_equal 'Cleared', row(list, 'long gone').dig('state', 'value')
    assert row(list, '95% full').dig('_actions_', 'acknowledge')
    assert_not row(list, '95% full').dig('_actions_', 'clear'), "a check's: it comes back while true"
    assert row(list, 'Import of a.csv failed').dig('_actions_', 'clear')
    assert_not row(list, 'long gone').dig('_actions_', 'acknowledge')
    assert_not row(list, '95% full').dig('_actions_', 'update'), 'read-only'
  end

  test 'nobody else: a member, a site admin simulating them' do
    as(data.member)
    assert_includes [ 401, 403 ], scaffold(:get, '/en/alerts').status
    assert_includes [ 401, 403, 404 ], scaffold(:put, "/en/alerts/#{alert('disk:/var').id}/acknowledge").status
    assert_nil alert('disk:/var').acknowledged_at
  end

  test 'acknowledged: no more repeats, in its history and the audit trail; once' do
    as(data.admin)
    result = scaffold(:put, "/en/alerts/#{alert('disk:/var').id}/acknowledge")
    assert_equal 200, result.status
    a = alert('disk:/var')
    assert_equal data.admin.id, a.acknowledged_by_id
    assert_equal %w[opened acknowledged], a.events.map(&:event)
    assert VueScaffold::Audit.unscoped.exists?(item_id: a.id, message: 'alert_acknowledged')
    assert_equal 'Acknowledged', row(items(scaffold(:get, '/en/alerts')), '95% full').dig('state', 'value')
    assert_includes [ 401, 403, 409 ], scaffold(:put, "/en/alerts/#{a.id}/acknowledge").status
  end

  test "an event's cleared by hand; a check's refused" do
    as(data.admin)
    assert_equal 200, scaffold(:put, "/en/alerts/#{alert('import_failed:1').id}/clear").status
    assert_not alert('import_failed:1').on?
    assert_equal %w[opened cleared_by_hand], alert('import_failed:1').events.map(&:event)
    assert VueScaffold::Audit.unscoped.exists?(message: 'alert_cleared')
    assert_includes [ 401, 403 ], scaffold(:put, "/en/alerts/#{alert('disk:/var').id}/clear").status
    assert alert('disk:/var').on?
  end

  test 'its page shows its history' do
    as(data.admin)
    show = scaffold(:get, "/en/alerts/#{alert('old').id}").body.dig('_scaffold_', 'record') || scaffold(:get, "/en/alerts/#{alert('old').id}").body
    assert_match(/opened.*cleared/, show.to_json)
  end

  test 'the health URL: counts by level, 503 while a critical one is on; not there while app alerts are off' do
    get '/_vs/alerts/health'
    assert_equal 503, response.status
    assert_equal({ 'status' => 'critical', 'open' => { 'info' => 1, 'warning' => 1, 'critical' => 1 } }, JSON.parse(response.body))
    VueScaffold::Alerts.clear!('disk:/var')
    get '/_vs/alerts/health'
    assert_equal 200, response.status
    VueScaffold.config.alerts.reset!
    get '/_vs/alerts/health'
    assert_equal 404, response.status
  end

  test "alerts off: the page refused to everyone, its menu hidden; registered all the same (an app configures it in to_prepare, after the pages register)" do
    assert VueScaffold::Paths.registry.key?('alerts')
    VueScaffold.config.alerts.reset!
    as(data.admin)
    assert_includes [ 401, 403 ], scaffold(:get, '/en/alerts').status
    assert_not VueScaffold::Alert.authorized_for?(data.admin, 'read')
    VueScaffold.config.alerts.kind :disk
    assert_equal 200, scaffold(:get, '/en/alerts').status
  end

  test 'd.alerts: the alerts on, the most serious first' do
    rows = VueScaffold::Dashboard::BuiltIn.alerts_data(10)
    assert_equal [ 'critical', 'warning', 'info' ], rows.map(&:first)
    assert_equal '95% full', rows.first[1]
    VueScaffold.config.alerts.reset!
    assert_empty VueScaffold::Dashboard::BuiltIn.alerts_data(10)
  end
end
