require 'test_helper'
require_relative 'harness'

# Unique values claimed across the cluster (§10), and duplicates made on both
# sides of a split settled when they meet (§11.2).
class ReplicationClaimsTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  H = ReplicationHarness
  Claims = VueScaffold::Replication::Claims

  setup do
    @a, @b, @c = @nodes = H.build(3)
    @conns = @nodes.to_h { |n| [ n.name, VueScaffold::Replication::Sql.connect(n.conninfo) ] }
  end

  teardown do
    @conns.each_value(&:close)
    H.teardown(@nodes)
  end

  # node's claims client: the others are its peers (or only those given)
  def claims(node, peers: @nodes - [ node ], **options)
    Claims.new(node.sql, peers.map { |p| [ p.origin, @conns[p.name] ] }, **options)
  end

  def insert_account(node, login, id: SecureRandom.uuid, email: nil)
    node.value("INSERT INTO app.accounts (id, login, email) VALUES ('#{id}', #{node.sql.quote(login)}, #{node.sql.quote(email)}) RETURNING id")
  end

  def claim_and_insert(node, login, id: SecureRandom.uuid, email: nil, peers: @nodes - [ node ])
    result = claims(node, peers: peers).claim('app.accounts', id, { 'id' => id, 'login' => login, 'email' => email })
    assert result.ok?, result.inspect
    insert_account(node, login, id: id, email: email)
  end

  test 'a unique value written without a claim is refused (VS001); other tables need none' do
    error = assert_raises(PG::Error) { insert_account(@a, 'tin') }
    assert_match(/not claimed across the cluster/, error.message)
    assert_equal 'VS001', error.result.error_field(PG::Result::PG_DIAG_SQLSTATE)
    @a.exec("INSERT INTO app.parents (name) VALUES ('no unique index')")
  end

  test 'a database not a node yet (no init: the first node seeding) claims nothing; its writes are plain' do
    @a.exec('DELETE FROM admin.vs_state')
    result = claims(@a).claim('app.accounts', (id = SecureRandom.uuid), { 'id' => id, 'login' => 'seeded' })
    assert result.ok?, result.inspect
    insert_account(@a, 'seeded', id: id)
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_claims'), 'no peer asked'
    claims(@a).withdraw_all(id, { 'app.accounts_login' => [ 'seeded' ] }) # (nothing to withdraw: no error)
  end

  test 'a claimed value saves; peers hold their grants until the row reaches them' do
    id = claim_and_insert(@a, 'Tin')
    assert_equal '0', @a.value('SELECT count(*) FROM admin.vs_claims'), 'the row holds it here now'
    assert_equal '1', @b.value('SELECT count(*) FROM admin.vs_claims')
    H.sync(@nodes)
    @nodes.each { |n| assert_equal '0', n.value('SELECT count(*) FROM admin.vs_claims'), n.name }
    @nodes.each { |n| assert_equal 'Tin', n.value("SELECT login FROM app.accounts WHERE id = '#{id}'"), n.name }
  end

  test 'a value taken on another node is refused at once, by the index\'s own normalization' do
    claim_and_insert(@a, 'Tin')
    H.sync(@nodes)
    result = claims(@c).claim('app.accounts', SecureRandom.uuid, { 'login' => 'TIN' })
    assert_equal :taken, result.status
    assert_equal 'app.accounts_login', result.index
  end

  test 'a value claimed for another record at the same moment: busy until the first is withdrawn or saved' do
    first = SecureRandom.uuid
    assert claims(@a).claim('app.accounts', first, { 'login' => 'x' }).ok?
    result = claims(@c, limit: 0.5).claim('app.accounts', SecureRandom.uuid, { 'login' => 'X' })
    assert_equal :busy, result.status
    claims(@a).withdraw_all(first, { 'app.accounts_login' => [ 'x' ] })
    assert claims(@c).claim('app.accounts', SecureRandom.uuid, { 'login' => 'X' }).ok?
  end

  test 'a node that does not answer counts as down' do
    dead = Object.new
    def dead.exec_params(*) = raise(PG::ConnectionBad, 'gone')
    def dead.pg = Object.new.tap { |o| def o.cancel = nil }
    result = Claims.new(@a.sql, [ [ @b.origin, @conns['b'] ], [ @c.origin, dead ] ]).claim('app.accounts', SecureRandom.uuid, { 'login' => 'solo' })
    assert result.ok?
  end

  test 'a partial index needs a claim only for rows inside it' do
    claim_and_insert(@a, 'one') # no email: only the login
    error = assert_raises(PG::Error) do
      id = SecureRandom.uuid
      claims(@a).claim('app.accounts', id, { 'login' => 'two' })
      insert_account(@a, 'two', id: id, email: 'two@example.org') # the email wasn't in the claim
    end
    assert_match(/accounts_email/, error.message)
  end

  test 'a cluster of one needs no claims' do
    VueScaffold::Replication::Node.remove!(@a.sql, 'b')
    VueScaffold::Replication::Node.remove!(@a.sql, 'c')
    insert_account(@a, 'alone')
  end

  test 'the same value saved on both sides of a split: the first keeps it everywhere, the other goes' do
    first = claim_and_insert(@a, 'dup', peers: []) # a and c can't reach each other (or b)
    sleep 0.002
    second = claim_and_insert(@c, 'DUP', peers: [])
    @c.exec("UPDATE app.accounts SET note = 'edited later' WHERE id = '#{second}'")
    H.sync(@nodes)
    @nodes.each do |n|
      assert_equal [ first ], n.rows("SELECT id FROM app.accounts WHERE lower(login) = 'dup'").flatten, n.name
    end
    assert_equal H.snapshot(@a), H.snapshot(@b)
    assert_equal H.snapshot(@a), H.snapshot(@c)
    loser = @c.rows("SELECT kind, record_id, detail->'row'->>'login' FROM admin.vs_conflicts WHERE kind = 'unique_loser'")
    assert_equal [ [ 'unique_loser', second, 'DUP' ] ], loser, 'recorded where the loser was made, with its row'
    assert_equal '0', @a.value("SELECT count(*) FROM admin.vs_conflicts WHERE kind = 'unique_loser'")
  end

  test 'an index settled after the fact needs no claim; duplicates are settled the same way' do
    VueScaffold::Replication.attach_all!(@a.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] },
                                                unique_opt_out: { 'app.accounts' => [ 'app.accounts_login' ] })
    VueScaffold::Replication.attach_all!(@c.sql, schemas: %w[app], local_columns: { 'app.parents' => %w[child_count] },
                                                unique_opt_out: { 'app.accounts' => [ 'app.accounts_login' ] })
    first = insert_account(@a, 'bulk')
    sleep 0.002
    insert_account(@c, 'Bulk')
    H.sync(@nodes)
    @nodes.each { |n| assert_equal [ first ], n.rows("SELECT id FROM app.accounts").flatten, n.name }
  end

  test 'claims left by a claimant that never saved are freed after a while; an unreachable claimant keeps them' do
    id = SecureRandom.uuid
    assert claims(@a).claim('app.accounts', id, { 'login' => 'ghost' }).ok? # a crashes before saving
    @b.exec("UPDATE admin.vs_claims SET created_at = now() - interval '2 minutes'")
    assert_equal 0, Claims.cleanup!(@b.sql, {}), 'a unreachable: kept'
    assert_equal 1, Claims.cleanup!(@b.sql, { @a.origin => @conns['a'] }), 'a says the record doesn\'t exist: freed'
    assert_equal '0', @b.value('SELECT count(*) FROM admin.vs_claims')
  end

  test 'settled: every node answers, and nothing is pending either way' do
    peers = ->(node) { (@nodes - [ node ]).to_h { |p| [ p.origin, @conns[p.name] ] } }
    H.sync(@nodes)
    assert Claims.settled?(@a.sql, peers[@a])
    @a.exec("INSERT INTO app.parents (name) VALUES ('not yet delivered')")
    assert_not Claims.settled?(@a.sql, peers[@a]), 'a has something b and c lack'
    assert_not Claims.settled?(@b.sql, peers[@b]), 'b lacks something of a\'s'
    H.sync(@nodes)
    assert Claims.settled?(@b.sql, peers[@b])
    assert_not Claims.settled?(@b.sql, peers[@b].except(@c.origin)), 'c unreachable: not settled'
  end

  test 'an any-node job: claimed by a majority, so never on both sides of a split' do
    job = SecureRandom.uuid
    assert_not claims(@a, peers: []).claim_job('admin.vs_jobs', job, 3), 'a alone: 1 of 3'
    assert claims(@b, peers: [ @c ]).claim_job('admin.vs_jobs', job, 3), 'b and c: 2 of 3'
    assert_not claims(@a).claim_job('admin.vs_jobs', job, 3), 'b holds it: a gets 1 of 3'
  end

  test 'an any-node job already run (its row running or done there): refused, so a node behind never runs it again' do
    job = SecureRandom.uuid
    @nodes.each { |n| n.exec("INSERT INTO admin.vs_jobs (id, job_class, data, kind) VALUES ('#{job}', 'X', '{}', 'any')") }
    assert claims(@b).claim_job('admin.vs_jobs', job, 3)
    [ @b, @c ].each { |n| n.exec("UPDATE admin.vs_jobs SET state = 'done' WHERE id = '#{job}'") } # (run on b; a hasn't heard)
    claims(@b).withdraw_all(job, { 'vs_jobs' => [ job ] })
    assert_not claims(@a).claim_job('admin.vs_jobs', job, 3), 'b and c know it ran: a gets 1 of 3'
    @c.exec("UPDATE admin.vs_jobs SET state = 'pending' WHERE id = '#{job}'") # (queued again: its own retry)
    @b.exec("UPDATE admin.vs_jobs SET state = 'running' WHERE id = '#{job}'")
    assert_not claims(@a, peers: [ @b ]).claim_job('admin.vs_jobs', job, 3), 'running on b: b refuses'
    assert claims(@a, peers: [ @c ]).claim_job('admin.vs_jobs', job, 3), 'pending again: granted'
  end

  # a cron slot's row, inserted on every node alike (one life: the slot's version)
  def cron_slot(id)
    version = @a.value('SELECT admin.vs_now()').to_i & ~0xFFFFF # (origin 0)
    @nodes.each do |node|
      node.sql.transaction do
        node.exec("SET LOCAL vs.version = '#{version}'")
        node.exec("INSERT INTO admin.vs_jobs (id, job_class, data, kind) VALUES ('#{id}', 'X', '{}', 'any')")
      end
    end
  end

  # Found by the soak test: b ran a cron slot and withdrew its claims
  # everywhere at once; c's row was still pending (b's running and done not
  # there yet), so c granted a's claim and the slot ran on a too, 70 ms later.
  test 'a job run: its claims elsewhere stay until its end arrives there, so a node behind can\'t claim it again' do
    job = SecureRandom.uuid
    cron_slot(job)
    assert claims(@b, peers: [ @c ]).claim_job('admin.vs_jobs', job, 3)
    H.deliver(@a, @c) # (another node's insert of the slot: pending, a claim on it kept)
    assert_equal '1', @c.value("SELECT count(*) FROM admin.vs_claims WHERE record_id = '#{job}'")
    @b.exec("UPDATE admin.vs_jobs SET state = 'running', node = 'b' WHERE id = '#{job}'")
    @b.exec("UPDATE admin.vs_jobs SET state = 'done' WHERE id = '#{job}'")
    VueScaffold::Replication::Jobs.release(@b.sql, job) # (b finished: its own claim)
    assert_not claims(@a).claim_job('admin.vs_jobs', job, 3), 'c still holds b\'s claim, b knows it ran: a gets 1 of 3'
    assert_equal [ [ @b.origin.to_s ] ], @c.rows("SELECT node FROM admin.vs_claims WHERE record_id = '#{job}'"), 'a\'s claim lost: its withdraw takes its own, never b\'s'
    assert_not claims(@a).claim_job('admin.vs_jobs', job, 3), 'still not, asked again'
    H.deliver(@b, @c)
    assert_equal '0', @c.value("SELECT count(*) FROM admin.vs_claims WHERE record_id = '#{job}'"), 'its end arrived: c\'s claim dropped'
    assert_not claims(@a).claim_job('admin.vs_jobs', job, 3), 'and c refuses it: done there'
  end

  test 'a job claim asked while the job is being started or ended there waits for it, and sees what it committed' do
    job = SecureRandom.uuid
    cron_slot(job)
    running = VueScaffold::Replication::Sql.connect(@c.conninfo)
    running.execute('BEGIN')
    running.execute("UPDATE admin.vs_jobs SET state = 'done', node = 'c' WHERE id = '#{job}'") # (c running it: not committed yet)
    asking = Thread.new { claims(@b, peers: [ @c ]).claim_job('admin.vs_jobs', job, 3) }
    sleep 0.5
    assert asking.alive?, 'c\'s grant waits for its transaction'
    running.execute('COMMIT')
    assert_not asking.value, 'then refused: done there'
  ensure
    running&.close
  end

  test 'a job\'s stale claim: dropped when the claimant never started it; kept while it runs there, or the claimant is out of reach' do
    job = SecureRandom.uuid
    cron_slot(job)
    age = -> { @c.exec("UPDATE admin.vs_claims SET created_at = now() - interval '2 minutes'") }
    assert claims(@b, peers: [ @c ]).claim_job('admin.vs_jobs', job, 3)
    @b.exec("UPDATE admin.vs_jobs SET state = 'running', node = 'b' WHERE id = '#{job}'") # (not delivered: c's row pending)
    age.call
    assert_equal 0, Claims.cleanup!(@c.sql, {}), 'b out of reach: kept'
    assert_equal 0, Claims.cleanup!(@c.sql, { @b.origin => @conns['b'] }), 'running on b: kept'
    @b.exec("UPDATE admin.vs_jobs SET state = 'done' WHERE id = '#{job}'")
    assert_equal 0, Claims.cleanup!(@c.sql, { @b.origin => @conns['b'] }), 'done on b, not here yet: kept (a would claim it)'
    @b.exec("UPDATE admin.vs_jobs SET state = 'pending', node = NULL WHERE id = '#{job}'") # (b crashed before it started: as if never)
    assert_equal 1, Claims.cleanup!(@c.sql, { @b.origin => @conns['b'] }), 'never started on b: freed'
  end

  test 'a row every node inserts alike (a cron slot) is one row, not lives of it' do
    id = SecureRandom.uuid
    version = @a.value('SELECT admin.vs_now()').to_i # origin 0
    [ @a, @b ].each do |node|
      node.sql.transaction do
        node.exec("SET LOCAL vs.version = '#{version}'")
        node.exec("INSERT INTO admin.vs_jobs (id, job_class, data, kind) VALUES ('#{id}', 'X', '{}', 'any')")
      end
    end
    @a.exec("UPDATE admin.vs_jobs SET state = 'running', node = 'a' WHERE id = '#{id}'")
    H.sync(@nodes)
    @nodes.each { |n| assert_equal %w[running a], n.rows("SELECT state, node FROM admin.vs_jobs WHERE id = '#{id}'").first, n.name }
  end

  # Found by the soak test: each node settling by itself diverged when a node
  # never saw the winner (deleted before it got there). The settling node now
  # logs the loser's delete, and every node follows it.
  test 'a settled value converges even where the winner was deleted before it arrived' do
    x = claim_and_insert(@a, 'tin')
    H.sync(@nodes)
    @c.exec("DELETE FROM app.accounts WHERE id = '#{x}'")
    H.deliver(@c, @b)                                      # b: tin is free
    y = claim_and_insert(@b, 'tin', peers: [])             # (cut off: claimed from nobody)
    H.deliver(@b, @a)                                      # a still has x: y loses here
    assert_nil @a.value("SELECT id FROM app.accounts WHERE id = '#{y}'")
    H.sync(@nodes)
    snapshots = @nodes.map { |n| H.snapshot(n)[:accounts] }
    assert_equal 1, snapshots.uniq.size, snapshots.inspect
    assert_empty snapshots.first, 'x deleted, y lost: no tin anywhere'
    lost = @b.rows("SELECT kind, detail->>'kept', detail->'row'->>'login' FROM admin.vs_conflicts WHERE record_id = '#{y}'")
    assert_equal [ [ 'unique_loser', x, 'tin' ] ], lost, 'b, where y was made, records why it went'
  end

  # Found by the soak test: a withdraw asked each peer in turn with no limit,
  # and a peer gone silent mid-call (its reply lost) held the writer for good.
  # A withdraw now waits for each peer only as long as a grant does.
  test 'a withdraw is not held by a peer that never answers' do
    id = SecureRandom.uuid
    assert claims(@a).claim('app.accounts', id, { 'id' => id, 'login' => 'slow' }).ok?
    blocker = VueScaffold::Replication::Sql.connect(@b.conninfo)
    blocker.execute('BEGIN')
    blocker.execute('SELECT * FROM admin.vs_claims FOR UPDATE')                # b's withdraw can't finish
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Timeout.timeout(30) { claims(@a, timeout: 1).withdraw_all(id, { 'app.accounts_login' => [ 'slow' ] }) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    assert_equal '0', @c.value('SELECT count(*) FROM admin.vs_claims'), 'the others withdrawn'
  ensure
    blocker&.close
  end
end
