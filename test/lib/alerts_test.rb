require 'test_helper'

# The app's own alerts (VueScaffold::Alerts, docs/design/app-alerts.md):
# kinds and checks declared in config.alerts, events raised and cleared,
# the round (checks due, expiry, pruning). Replication is off here: one
# node, the cluster's checks run here.
class AlertsTest < ActiveSupport::TestCase
  setup do
    VueScaffold.config.alerts.reset!
    @now = Time.utc(2026, 12, 26, 12, 0, 0)
  end

  teardown { VueScaffold.config.alerts.reset! }

  def alerts = VueScaffold.config.alerts
  def alert(key) = VueScaffold::Alert.unscoped.find(VueScaffold::Alerts.id_for(key))
  def events(key) = alert(key).events.map(&:event)

  test 'off until configured: the round does nothing' do
    VueScaffold::Alerts.raise!('import_failed:1', 'failed', now: @now) # (an event is kept all the same)
    assert_not alerts.configured?
    assert_equal false, VueScaffold::Alerts.round!(now: @now + 2.days)
    assert alert('import_failed:1').on?
    alerts.kind :import_failed, expire: 1.day
    assert alerts.configured?
    assert VueScaffold::Alerts.round!(now: @now + 2.days)
    assert_not alert('import_failed:1').on?
  end

  test 'kinds and checks: wrong options refused' do
    assert_raises(ArgumentError) { alerts.kind :disk, level: :urgent }
    assert_raises(ArgumentError) { alerts.kind :disk, scope: :site }
    assert_raises(ArgumentError) { alerts.kind :disk, colour: :red }
    assert_raises(ArgumentError) { alerts.kind 'disk:var' }
    assert_raises(ArgumentError) { alerts.kind :disk, to: 'ops@example.org' }
    assert_raises(ArgumentError) { alerts.kind :alerts_check_failed }
    assert_raises(ArgumentError) { alerts.check(:disk, every: 10) { {} } }
    assert_raises(ArgumentError) { alerts.check(:disk, every: 60) }
    assert_raises(ArgumentError) { alerts.to = 'ops@example.org' }
    kind = alerts.kind :disk, level: :critical, scope: :node, delay: 5.minutes
    assert_equal [ 'critical', 'node', 300, 86_400, nil ], kind.to_h.values_at(:level, :scope, :delay, :repeat, :expire)
    assert_equal [ 'warning', 'cluster' ], alerts.kind_for('other').to_h.values_at(:level, :scope)
  end

  test 'an event: opened, re-raised, changed, cleared, reopened (acknowledgement gone)' do
    user = GemData.user('alerter')
    assert_equal :opened, VueScaffold::Alerts.write('import_failed:42', 'Import of a.csv failed', record: user, details: { line: 3 }, now: @now)
    a = alert('import_failed:42')
    assert_equal [ 'import_failed', 'warning', nil, nil, user, { 'line' => 3 } ], [ a.kind, a.level, a.node, a.check_name, a.record, a.details ]
    assert VueScaffold::Alert.open?('import_failed:42')
    assert_equal :unchanged, VueScaffold::Alerts.write('import_failed:42', 'Import of a.csv failed', record: user, details: { line: 3 }, now: @now + 60)
    assert_equal [ @now + 60, 0 ], alert('import_failed:42').values_at(:raised_at, :lock_version) # (raised_at only: quiet)
    assert_equal :updated, VueScaffold::Alerts.write('import_failed:42', 'Import of a.csv failed again', level: :critical, now: @now + 120)
    assert_equal [ 'critical', 1, @now ], alert('import_failed:42').values_at(:level, :lock_version, :opened_at)
    alert('import_failed:42').update_columns(acknowledged_at: @now, acknowledged_by_id: user.id, notified_at: @now)
    assert VueScaffold::Alerts.clear!('import_failed:42', now: @now + 300)
    assert_not VueScaffold::Alert.open?('import_failed:42')
    assert_not VueScaffold::Alert.clear!('import_failed:42') # (not on: nothing)
    VueScaffold::Alerts.raise!('import_failed:42', 'Back', now: @now + 600)
    a = alert('import_failed:42')
    assert_equal [ @now + 600, nil, nil, nil, nil ], [ a.opened_at, a.cleared_at, a.acknowledged_at, a.acknowledged_by_id, a.notified_at ]
    assert_equal %w[opened cleared reopened], events('import_failed:42')
    assert_equal 1, VueScaffold::Alert.unscoped.where(key: 'import_failed:42').count
  end

  test 'raise! never raises' do
    assert_nil VueScaffold::Alert.raise!('', 'no key')
    assert_nil VueScaffold::Alert.raise!('x', 'bad level', level: :urgent)
  end

  test "a check: its keys opened, kept while returned, cleared when gone; others' untouched; run every so often" do
    found = { 'disk:/var' => '95% full', 'disk:/home' => { message: '91% full', level: :critical, details: { used: 91 } } }
    runs = 0
    alerts.check(:disk, every: 5.minutes) { |_now| runs += 1; found.dup }
    alerts.check(:other, every: 5.minutes) { |_now| { 'other' => 'there' } }
    VueScaffold::Alerts.raise!('disk:/tmp', 'an event of the same kind', now: @now)
    assert VueScaffold::Alerts.round!(now: @now)
    assert_equal [ 'disk', 'critical', { 'used' => 91 } ], alert('disk:/home').values_at(:check_name, :level, :details)
    assert_equal 1, runs
    VueScaffold::Alerts.round!(now: @now + 4.minutes)
    assert_equal 1, runs # (not due)
    found.delete('disk:/var')
    VueScaffold::Alerts.round!(now: @now + 5.minutes)
    assert_equal 2, runs
    assert_not alert('disk:/var').on?
    assert alert('disk:/home').on?
    assert alert('disk:/tmp').on? # (an event: not the check's)
    assert alert('other').on?
    assert_equal 0, alert('disk:/home').lock_version # (returned unchanged: not written)
  end

  test "a check that fails: reported, its keys kept; cleared when it works again" do
    broken = true
    alerts.check(:disk, every: 1.minute) { |_now| raise 'df: not found' if broken; {} }
    VueScaffold::Alerts.write('disk:/var', 'full', check: 'disk', now: @now)
    VueScaffold::Alerts.round!(now: @now)
    failed = alert('alerts_check_failed:disk')
    assert failed.on?
    assert_match(/The alert check disk failed: RuntimeError: df: not found \(.*alerts_test\.rb:\d+\)/, failed.message)
    assert alert('disk:/var').on?
    broken = false
    VueScaffold::Alerts.round!(now: @now + 1.minute)
    assert_not alert('alerts_check_failed:disk').on?
    assert_not alert('disk:/var').on?
  end

  test "a check's key of the other scope: skipped, reported" do
    alerts.kind :service, scope: :node
    alerts.check(:mixed, every: 1.minute) { |_now| { 'service:dns' => 'down', 'tunnel:1' => 'down' } }
    VueScaffold::Alerts.round!(now: @now)
    assert alert('tunnel:1').on?
    assert_not VueScaffold::Alert.unscoped.exists?(key: 'service:dns')
    assert_match(/returned service:dns of a node kind \(a cluster check: skipped\)/, alert('alerts_check_failed:mixed').message)
  end

  test "a node kind's id carries the node; a cluster kind's doesn't" do
    alerts.kind :service, scope: :node
    original = VueScaffold::Alerts.method(:node)
    VueScaffold::Alerts.define_singleton_method(:node) { 'node1' }
    assert_equal VueScaffold::Alerts.id_for('service:dns', node: 'node1'), VueScaffold::Alerts.id_for('service:dns')
    assert_not_equal VueScaffold::Alerts.id_for('service:dns', node: 'node2'), VueScaffold::Alerts.id_for('service:dns')
    assert_equal VueScaffold::Alerts.id_for('tunnel:1', node: 'node2'), VueScaffold::Alerts.id_for('tunnel:1')
    VueScaffold::Alerts.raise!('service:dns', 'down', now: @now)
    assert_equal 'node1', alert('service:dns').node
  ensure
    VueScaffold::Alerts.define_singleton_method(:node, original) if original
  end

  test 'expired events cleared; cleared alerts pruned with their history after 90 days' do
    alerts.kind :copied_config, expire: 1.day
    VueScaffold::Alerts.raise!('copied_config:7', 'used in two places', now: @now)
    VueScaffold::Alerts.raise!('old', 'long gone', now: @now - 100.days)
    VueScaffold::Alerts.clear!('old', now: @now - 91.days)
    VueScaffold::Alerts.round!(now: @now + 23.hours)
    assert alert('copied_config:7').on?
    assert_not VueScaffold::Alert.unscoped.exists?(key: 'old')
    assert_equal 0, VueScaffold::AlertEvent.unscoped.where(message: 'long gone').count
    VueScaffold::Alerts.round!(now: @now + 25.hours)
    assert_equal %w[opened expired], events('copied_config:7')
  end

  test 'the old config.alerts = [callables] still feeds replication (until the move)' do
    callable = ->(_now) { { 'x' => 'y' } }
    VueScaffold.config.alerts = [ callable ]
    assert_equal [ callable ], alerts.legacy
    assert_not alerts.configured?
    found = {}
    VueScaffold::Replication::Alerts.app_alerts(found, @now)
    assert_equal({ 'x' => 'y' }, found)
  end
end
