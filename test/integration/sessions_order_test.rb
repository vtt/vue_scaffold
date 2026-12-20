require 'test_helper'

# Sessions open with the signed-in ones' latest first, then the guests'
# (a visitor's session has no login): every new visitor never on top.
class SessionsOrderTest < ScaffoldTestCase
  def row(login, at)
    ActiveRecord::SessionStore::Session.create!(session_id: SecureRandom.hex(16), data: login ? { 'login' => login, 'user_id' => SecureRandom.uuid } : {}).tap { |s| s.update_columns(updated_at: at) }
  end

  test 'signed in first, each kind by its latest; a header clicked: by that alone' do
    sign_in(data.admin)
    older, guest_new, newer, guest_old = row('zoe', 3.minutes.ago), row(nil, 1.minute.ago), row('ann', 2.minutes.ago), row(nil, 4.minutes.ago)
    ids = ->(result) { result.body['_scaffold_']['items'].map { |i| i['id'] } & [ older, guest_new, newer, guest_old ].map(&:id) }
    opened = scaffold(:get, '/en/sessions', { _pagination_: { size: 100 } })
    assert_equal [ newer, older, guest_new, guest_old ].map(&:id), ids.(opened)
    assert_equal %w[guest updated_at], opened.body['_scaffold_']['sorting']['_order_']
    by_time = scaffold(:get, '/en/sessions', { _sorting_: { _order_: [ 'updated_at' ], updated_at: 'sort-up' }.to_json, _pagination_: { size: 100 } })
    assert_equal [ guest_new, newer, older, guest_old ].map(&:id), ids.(by_time)
  end
end
