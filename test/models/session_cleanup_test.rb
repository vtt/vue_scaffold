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

  test 'the job does it, scheduled daily by its CRON' do
    old = session(written: Time.now - VueScaffold::Security.expiry - 1.minute)
    perform_enqueued_jobs { VueScaffold::SessionsCleanupJob.perform_later }
    assert_not VueScaffold::Session.unscoped.exists?(old.id)
    assert_equal '11 0 * * *', VueScaffold::SessionsCleanupJob::CRON
  end
end
