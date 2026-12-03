require 'test_helper'

# What the database refuses (a unique index, a foreign key, a not-null, check
# or exclusion constraint) comes back as a message on the field, or for the
# form as a whole, never a failure; the transaction carries on. Badge has
# these rules in the database only (no validations).
class DatabaseRefusalsTest < ScaffoldTestCase
  setup { sign_in(data.admin) }

  def create(attrs) = scaffold(:post, '/en/badges', attrs)

  test 'a unique index, a check constraint, a missing foreign key, a not-null column, an exclusion constraint' do
    assert_equal 201, create(name: 'Gold').status
    result = create(name: 'Gold')
    assert_equal [ 406, { 'name' => [ 'has already been taken' ] } ], [ result.status, result.body['errors'] ]
    assert_equal({ 'points' => [ 'Not allowed (badges_points_check)' ] }, create(name: 'Neg', points: -1).body['errors'])
    assert_equal({ 'project_id' => [ 'Does not exist (it may have been deleted)' ] }, create(name: 'Lost', project_id: SecureRandom.uuid).body['errors'])
    assert_equal({ 'name' => [ "can't be blank" ] }, create(points: 1).body['errors'])
    assert_equal 201, create(name: 'Early', window: { from: '2026-01-01T00:00:00.000Z', to: '2026-01-10T00:00:00.000Z' }).status
    assert_equal({ 'window' => [ 'Overlaps another record' ] }, create(name: 'Clash', window: { from: '2026-01-05T00:00:00.000Z', to: '2026-01-20T00:00:00.000Z' }).body['errors'])
    assert_equal 201, create(name: 'Silver').status # the transaction carries on
    assert_equal %w[Early Gold Silver], Badge.order(:name).pluck(:name)
  end

  test 'an edit and a batch edit refused by the database say why' do
    gold = Badge.create!(name: 'Gold')
    silver = Badge.create!(name: 'Silver')
    result = scaffold(:put, "/en/badges/#{silver.id}", { name: 'Gold', lock_version: silver.lock_version })
    assert_equal [ 406, [ 'has already been taken' ] ], [ result.status, result.body.dig('errors', 'name') ]
    result = scaffold(:put, '/en/badges/0', { points: -5, _batch_: [ gold, silver ].map { |b| { 'id' => b.id, 'label' => b.name, 'lock_version' => b.lock_version } } })
    assert_match(/Gold.*Not allowed \(badges_points_check\)/, result.body.dig('_message_', 'text'))
  end

  test 'a delete the database refuses (still used elsewhere) says by what' do
    project = data[:project]
    Badge.create!(name: 'Team', project_id: project.id)
    result = scaffold(:delete, "/en/projects/#{project.id}", { lock_version: project.lock_version })
    assert_equal 200, result.status
    assert_match(/It is still used by badges/, result.body.dig('_message_', 'text'))
    assert Project.exists?(project.id)
  end
end
