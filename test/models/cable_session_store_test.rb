require 'test_helper'

# The socket's session writes (VueScaffold::Cable::SessionStore) change only
# their own keys, in the database: an HTTP request of the same session that
# wrote meanwhile (a confirmation, a passkey's challenge) keeps what it wrote.
class CableSessionStoreTest < ActiveSupport::TestCase
  def row = ActiveRecord::SessionStore::Session.find(@record.id)

  setup do
    @record = ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: { 'user_id' => 'u1', 'timestamp' => 1 })
  end

  test "a socket's write keeps what an HTTP request wrote after the socket read the row" do
    store = VueScaffold::Cable::SessionStore.new(ActiveRecord::SessionStore::Session.find(@record.id)) # (read now)
    http = ActiveRecord::SessionStore::Session.find(@record.id)                                       # (an HTTP request, meanwhile)
    http.data = http.data.merge('vs_confirmed_at' => 99, 'vs_passkey' => { 'challenge' => 'c' })
    http.save!
    store.merge!(timestamp: 2, url: '/x')
    store['page_size'] = 50
    assert_equal({ 'user_id' => 'u1', 'timestamp' => 2, 'url' => '/x', 'page_size' => 50, 'vs_confirmed_at' => 99, 'vs_passkey' => { 'challenge' => 'c' } }, row.data)
    assert_equal 50, store['page_size']                                                                 # (what the socket sees)
    assert_equal 1, store.delete(:user_id).then { 1 }
    assert_not row.data.key?('user_id')
    assert_equal 99, row.data['vs_confirmed_at']
  end
end
