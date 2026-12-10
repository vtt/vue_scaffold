require 'test_helper'

# Export from a screen (_background_): queued (VueScaffold::ExportJob), its
# id back at once; the job writes the file as the user who asked, sends its
# progress and its link to their browsers, and the file downloads for them
# only (serialize_download), while it's kept. Authorized again when the job
# runs. Without _background_: streamed as before.
class ExportJobTest < ScaffoldTestCase
  def project = data[:project]

  def queue_export(path, params = {})
    get path, params: params.merge(_background_: 1), as: :json
    assert_response :ok
    response.parsed_body.dig('_export_', 'id')
  end

  def statuses(user) = VueScaffold::Serialization::Pending.statuses(user)

  test 'queued: its id back at once, the file written by the job, downloaded by whoever asked; the same file as streamed' do
    sign_in(data.admin)
    token = queue_export("/en/projects/#{project.id}/serialize")
    assert_match(/\A\h{32}\z/, token)
    assert_equal [ 'queued' ], statuses(data.admin).map { |s| s['state'] }
    assert_enqueued_jobs 1, only: VueScaffold::ExportJob
    perform_enqueued_jobs(only: VueScaffold::ExportJob)
    done = statuses(data.admin).first
    assert_equal [ 'export', 'done', true, 3 ], done.values_at('kind', 'state', 'ok', 'records') # (the project, its task, its note)
    assert_equal "/en/projects/serialize_download?_export_=#{token}", done['url']
    get done['url']
    assert_response :ok
    assert_match(/attachment; filename="projects-apollo-.*\.vsdump"/, response.headers['Content-Disposition'])
    document = unseal(response.body)
    assert_equal [ 'Project', 1 ], document.values_at('model', 'count')                # (one root)
    get "/en/projects/#{project.id}/serialize"                                  # (without _background_: streamed, the same records)
    assert_equal document['records'].map { |r| r['id'] }, unseal(response.body)['records'].map { |r| r['id'] }
  end

  test "the whole list, under a parent row: as streamed; someone else can't download it" do
    sign_in(data.admin)
    token = queue_export('/en/projects/serialize_all')
    perform_enqueued_jobs(only: VueScaffold::ExportJob)
    url = statuses(data.admin).first['url']
    delete '/en/sessions/current' rescue nil
    sign_in(data.member)
    get url
    assert_response :not_found                                                   # (the admin's: not theirs)
    assert VueScaffold::Serialization::Exports.meta(token)
  end

  test "authorized again when the job runs: a permission gone by then, refused, nothing written" do
    VueScaffold::Permission.create!(group: data[:group], name: 'serialize', item: project, permissible_self: true, permissible_descendants: true)
    bump(data.member)
    sign_in(data.member)
    token = queue_export("/en/projects/#{project.id}/serialize")
    assert token
    VueScaffold::Permission.where(name: 'serialize').delete_all
    bump(data.member)
    perform_enqueued_jobs(only: VueScaffold::ExportJob)
    done = statuses(data.member).first
    assert_equal [ 'done', false ], done.values_at('state', 'ok')
    assert_nil VueScaffold::Serialization::Exports.meta(token)
    get "/en/projects/serialize_download?_export_=#{token}"
    assert_response :not_found
  end

  test 'its progress and result are kept for the browsers that connect later, until downloaded (seen)' do
    sign_in(data.admin)
    token = queue_export("/en/projects/#{project.id}/serialize")
    perform_enqueued_jobs(only: VueScaffold::ExportJob)
    assert_equal [ token ], statuses(data.admin).map { |s| s['id'] }
    assert_equal 'export', VueScaffold::Serialization::Pending.seen!(token, data.admin)['kind']
    assert_empty statuses(data.admin)
  end

  test 'no usable encryption key: refused at once, nothing queued' do
    sign_in(data.admin)
    serialization = VueScaffold::Serialization.singleton_class
    serialization.alias_method :encryption_key_before_test, :encryption_key
    serialization.define_method(:encryption_key) { raise VueScaffold::Serialization::Error, 'no key' }
    get '/en/projects/serialize_all', params: { _background_: 1 }, as: :json
    assert_response :unprocessable_entity
    assert_no_enqueued_jobs only: VueScaffold::ExportJob
  ensure
    serialization.alias_method :encryption_key, :encryption_key_before_test
  end
end
