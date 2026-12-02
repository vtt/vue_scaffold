require 'test_helper'

# Records what every scaffold screen returns for its read actions, as an
# administrator and as a member whose team covers one project.
#   SNAPSHOT_UPDATE=1 bin/test test/integration/scaffold_read_test.rb   # re-record after an intended change
class ScaffoldReadTest < ScaffoldTestCase
  # path => GemData record key, or a lambda, for show/edit
  SCREENS = {
    'audits' => ->(d) { VueScaffold::Audit.unscoped.where(item_type: 'Project', item_id: d[:project].id).order(:created_at).first },
    'comments' => :comment,
    'configurations' => ->(_d) { VueScaffold::Configuration.unscoped.order(:name).first },
    'groups' => :group,
    'helps' => ->(_d) { VueScaffold::Help.unscoped.find_or_create_by!(name: 'home') { |h| h.title = 'Help'; h.content = '<p>Welcome</p>' } },
    'languages' => ->(_d) { VueScaffold::Language.unscoped.order(:code).first },
    'memberships' => :membership,
    'menus' => ->(_d) { VueScaffold::Menu.unscoped.order(:label, :name).first },
    'permissions' => ->(d) { d[:group].permissions.order(:name).first },
    'sessions' => ->(_d) { VueScaffold::Session.unscoped.order(:created_at).last },
    'translations' => ->(_d) { VueScaffold::Translation.unscoped.order(:key).first },
    'users' => ->(d) { d.admin },
    'projects' => :project,
    'tasks' => :task
  }.freeze

  SCREENS.each do |path, record_key|
    model = VueScaffold::Model.model_for(path)

    %i[admin member].each do |role|
      test "#{path} read actions as #{role}" do
        record = record_key.is_a?(Proc) ? record_key.call(data) : data[record_key]
        sign_in(data.public_send(role))
        record = VueScaffold::Session.unscoped.order(:created_at).last if path == 'sessions' # the one signing in just made
        base = "/en/#{path}"
        dir = "read/#{path}/#{role}"

        assert_scaffold_snapshot "#{dir}/index", scaffold(:get, base)
        assert_scaffold_snapshot "#{dir}/index_search", scaffold(:get, base, { _searching_: { text: 'a' } })
        assert_scaffold_snapshot "#{dir}/index_page_size", scaffold(:get, base, { _pagination_: { page: 1, size: 2 } })
        # Audits cannot be created or edited (actions disabled); their forms list
        # every audit, and nested audits share timestamps, so order is arbitrary.
        form_actions = path != 'audits'
        assert_scaffold_snapshot "#{dir}/new", scaffold(:get, "#{base}/new") if form_actions
        if record
          assert_scaffold_snapshot "#{dir}/show", scaffold(:get, "#{base}/#{record.id}")
          assert_scaffold_snapshot "#{dir}/edit", scaffold(:get, "#{base}/#{record.id}/edit") if form_actions
          assert_scaffold_snapshot "#{dir}/index_row", scaffold(:get, base, { id: record.id })
        end
        assert_scaffold_snapshot "#{dir}/recycle_list", scaffold(:get, "#{base}/recycle_list") if model.vs_features.include?(:auditing)
      end
    end
  end
end
