require 'test_helper'

# Expired sessions (not written for longer than session_expiry) are deleted
# daily by VueScaffold::SessionsCleanupJob; immutable users' sessions stay.
class SessionCleanupTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup { @data = GemData.build }

  def session(user = nil, written:)
    ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: user ? { 'user_id' => user.id } : {}).tap do |s|
      VueScaffold::Session.unscoped.where(id: s.id).update_all(updated_at: written)
    end
  end

  test 'deletes sessions older than session_expiry, keeps recent ones and immutable users\' ' do
    expiry = VueScaffold::Security.expiry
    old_visitor = session(written: Time.now - expiry - 1.minute)
    old_member = session(@data.member, written: Time.now - expiry - 1.minute)
    keeper = VueScaffold::User.create!(login: 'kiosk', name: 'Kiosk', email: 'kiosk@example.org', password: GemData::PASSWORD, enabled: true, immutable: true)
    old_kiosk = session(keeper, written: Time.now - expiry - 1.day)
    recent = session(@data.member, written: Time.now - expiry + 1.minute)
    assert_equal 2, VueScaffold::Session.delete_expired!
    assert_equal [ old_kiosk.id, recent.id ].sort, VueScaffold::Session.unscoped.where(id: [ old_visitor, old_member, old_kiosk, recent ].map(&:id)).pluck(:id).sort
  end

  test 'the job does it, daily: once for the cluster with replication (on every node at once, their deletes deadlocked), else by the backend\'s cron' do
    old = session(written: Time.now - VueScaffold::Security.expiry - 1.minute)
    perform_enqueued_jobs { VueScaffold::SessionsCleanupJob.perform_later }
    assert_not VueScaffold::Session.unscoped.exists?(old.id)
    assert_nil VueScaffold::SessionsCleanupJob.vs_cron_schedule, 'replication off'
    r = VueScaffold::Replication
    r.instance_variable_set(:@settings, r::Settings.new('node' => 'a', 'address' => 'x'))
    schedule = VueScaffold::SessionsCleanupJob.vs_cron_schedule
    assert [ schedule.match?(Time.utc(2026, 12, 28, 0, 11)), schedule.match?(Time.utc(2026, 12, 28, 0, 12)) ] == [ true, false ], 'daily at 00:11'
    assert_equal [ :any, nil ], VueScaffold::SessionsCleanupJob.vs_replicated_as, 'on whichever node claims the slot'
  ensure
    r&.remove_instance_variable(:@settings)
  end
end
