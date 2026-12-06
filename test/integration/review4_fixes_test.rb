require 'test_helper'

# Review 4's fixes: the one-time password set up at sign-in is the
# session's own, and turning one on emails the user; a changed email tells
# the address it had; a kiosk user made an ordinary one changes its password
# at the next sign-in; spaces of any kind are no password; a malformed
# _nesting_ is a bad request; a recover after an expunge finds nothing.
class Review4FixesTest < ScaffoldTestCase
  include ActionMailer::TestHelper

  def setting(name, value)
    VueScaffold::Configuration.find_or_initialize_by(name: name).tap { |c| c.category = 'integer'; c.value = value.to_s }.then { |c| VueScaffold.trusted_write { c.save! } }
    VueScaffold::Model.clear_configs
  end

  def offered(login)
    post '/en/sessions', params: { login: login, password: GemData::PASSWORD }, as: :json
    assert_equal 428, response.status
    response.parsed_body['otp_secret']
  end

  test "one required: the secret offered is this session's own; another's (someone holding the password) never enrolls" do
    setting('session_mfa_required', 1)
    admin = data.admin
    attacker = offered(admin.login)
    reset!                                                                      # (the user, in their own browser)
    mine = offered(admin.login)
    assert_not_equal attacker, mine
    assert_nil admin.reload.tokens['otp_pending']                               # (kept in no record)
    post '/en/sessions', params: { login: admin.login, password: GemData::PASSWORD, otp: ROTP::TOTP.new(attacker).now }, as: :json
    assert_equal 424, response.status                                           # (the attacker's secret: refused here)
    assert_emails(1) do
      post '/en/sessions', params: { login: admin.login, password: GemData::PASSWORD, otp: ROTP::TOTP.new(mine).now }, as: :json
      assert_equal 200, response.status
      perform_enqueued_jobs
    end
    assert_equal mine, admin.reload.tokens['otp']
    assert_includes ActionMailer::Base.deliveries.last.subject, 'sign-in method was connected'
  end

  test 'a changed email: the address it had is told' do
    member = data.member
    old = member.email
    sign_in(member)
    perform_enqueued_jobs do
      assert_equal 200, scaffold(:put, '/en/users/profile', { email: 'moved@example.org', lock_version: member.reload.lock_version }).status
    end
    mail = ActionMailer::Base.deliveries.last
    assert_equal [ old ], mail.to
    assert_includes mail.body.encoded, 'moved@example.org'
  end

  test 'a kiosk user made an ordinary one changes its password at the next sign-in; spaces of any kind are no password' do
    kiosk = user('kiosk', immutable: true)
    sign_in(data.admin)
    assert_equal 200, scaffold(:put, "/en/users/#{kiosk.id}", { immutable: false, lock_version: kiosk.reload.lock_version }).status
    assert kiosk.reload.force_password_change
    assert VueScaffold::Security.blank_password?("   ​")
    assert_not_nil VueScaffold::Security.password_error(" " * 20)
    other = user('kiosk2', immutable: true)
    result = scaffold(:put, "/en/users/#{other.id}", { password: " " * 4, password_confirmation: " " * 4, lock_version: other.reload.lock_version })
    assert_equal 406, result.status
  end

  test 'a _nesting_ whose parent is a list or an object: a bad request' do
    sign_in(data.admin)
    [ [ data[:project].id ], { 'id' => data[:project].id } ].each do |parent_id|
      result = scaffold(:get, '/en/tasks', { _nesting_: { parent: 'Project', parent_id: parent_id, association: 'tasks' }.to_json })
      assert_equal 400, result.status
    end
  end

  test 'a deletion closed meanwhile (expunged) is not recovered after' do
    sign_in(data.admin)
    task = data[:task]
    assert_equal 200, scaffold(:delete, "/en/tasks/#{task.id}", { lock_version: task.lock_version }).status
    audit = VueScaffold::Audit.unscoped.find_by!(item_type: 'Task', item_id: task.id, event: 'deleted')
    assert_equal 200, scaffold(:delete, "/en/tasks/#{audit.id}/recycle_expunge").status
    assert_equal 404, scaffold(:post, "/en/tasks/#{audit.id}/recycle_recover").status
    assert_not Task.exists?(task.id)
  end
end
