require 'test_helper'

# A child the app doesn't audit, two levels down (a domain's mailbox's
# folder): deleted as Rails deletes a dependent, destroyed_by_association
# set, so its own callbacks see it go with its parent (a system folder that
# refuses a delete of its own still goes with its mailbox).
class DeleteDependentsUnauditedTest < ScaffoldTestCase
  setup do
    uuid = VueScaffold::AuditPartitions.uuidv7_sql
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.du_sites (id uuid PRIMARY KEY DEFAULT #{uuid}, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.du_boxes (id uuid PRIMARY KEY DEFAULT #{uuid}, site_id uuid REFERENCES public.du_sites(id), name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.du_folders (id uuid PRIMARY KEY DEFAULT #{uuid}, box_id uuid REFERENCES public.du_boxes(id), system boolean NOT NULL DEFAULT false, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
    SQL
    define_models
    [ DuSite, DuBox ].each do |model|
      model.instance_variable_set(:@vs_scaffolded, true)
      model.reset_column_information
      VueScaffold::Auditable.ensure_column(model)
    end
    DuFolder.reset_column_information
  end

  teardown do
    [ DuSite, DuBox ].each { |model| model.instance_variable_set(:@vs_scaffolded, false) }
    VueScaffold::Paths.reset!
    %w[public.du_sites public.du_boxes public.du_folders].each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) }
  end

  def define_models
    return if Object.const_defined?(:DuSite)
    Object.const_set(:DuSite, Class.new(ApplicationRecord) { self.table_name = 'public.du_sites'; scaffold :private, :auditing; def to_label = name; has_many :boxes, class_name: 'DuBox', foreign_key: :site_id, dependent: :destroy })
    Object.const_set(:DuBox, Class.new(ApplicationRecord) { self.table_name = 'public.du_boxes'; scaffold :private, :auditing; def to_label = name; belongs_to :site, class_name: 'DuSite', optional: true; has_many :folders, class_name: 'DuFolder', foreign_key: :box_id, dependent: :destroy })
    Object.const_set(:DuFolder, Class.new(ActiveRecord::Base) do # (not the gem's: no auditing, plain Rails)
      self.table_name = 'public.du_folders'
      belongs_to :box, class_name: 'DuBox', optional: true
      before_destroy { throw :abort if system && !destroyed_by_association } # (a system folder: only with its box)
    end)
  end

  test "a site deleted: its boxes, and their folders (a system one too: destroyed by its box's association)" do
    site = DuSite.create!(name: 'Site')
    box = DuBox.create!(name: 'Box', site: site)
    inbox = DuFolder.create!(name: 'Inbox', box: box, system: true)
    DuFolder.create!(name: 'Mine', box: box)
    VueScaffold.trusted_write { site.destroy! }
    assert_not DuBox.exists?(box.id)
    assert_equal 0, DuFolder.count
    assert_raises(ActiveRecord::RecordNotDestroyed) { DuFolder.create!(name: 'Inbox', system: true).destroy! } # (on its own: still refused)
    assert_not DuFolder.exists?(inbox.id)
  end
end
