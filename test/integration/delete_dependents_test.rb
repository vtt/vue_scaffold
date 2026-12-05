require 'test_helper'

# Deleting a record does what its associations declare (dependent:), at
# every level, as Rails would: :destroy and :delete_all children go with it
# (kept with it in the recycle bin), :nullify ones lose the link, restrict
# ones refuse, and the children of an association declaring nothing stay.
class DeleteDependentsTest < ScaffoldTestCase
  TABLES = %w[public.dd_shelves public.dd_bookcases public.dd_books public.dd_bookmarks public.dd_stamps public.dd_tags public.dd_covers public.dd_readers].freeze

  setup do
    uuid = VueScaffold::AuditPartitions.uuidv7_sql
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE public.dd_shelves (id uuid PRIMARY KEY DEFAULT #{uuid}, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.dd_bookcases (id uuid PRIMARY KEY DEFAULT #{uuid}, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.dd_books (id uuid PRIMARY KEY DEFAULT #{uuid}, shelf_id uuid REFERENCES public.dd_shelves(id), bookcase_id uuid REFERENCES public.dd_bookcases(id),
        name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.dd_bookmarks (id uuid PRIMARY KEY DEFAULT #{uuid}, book_id uuid REFERENCES public.dd_books(id), name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.dd_stamps (id uuid PRIMARY KEY DEFAULT #{uuid}, book_id uuid REFERENCES public.dd_books(id), name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.dd_tags (id uuid PRIMARY KEY DEFAULT #{uuid}, shelf_id uuid, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.dd_covers (id uuid PRIMARY KEY DEFAULT #{uuid}, book_id uuid REFERENCES public.dd_books(id) ON DELETE CASCADE, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      CREATE TABLE public.dd_readers (id uuid PRIMARY KEY DEFAULT #{uuid}, book_id uuid REFERENCES public.dd_books(id) ON DELETE SET NULL, name varchar NOT NULL, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
    SQL
    define_models
    models.each do |model|
      model.instance_variable_set(:@vs_scaffolded, true)
      model.reset_column_information
      VueScaffold::Auditable.ensure_column(model)
    end
    @shelf = DdShelf.create!(name: 'Shelf')
    @bookcase = DdBookcase.create!(name: 'Bookcase')
    @book = DdBook.create!(name: 'Book', shelf: @shelf, bookcase: @bookcase)   # two parents
    @bookmark = DdBookmark.create!(name: 'Bookmark', book: @book)
    @tag = DdTag.create!(name: 'Tag', shelf_id: @shelf.id)
  end

  teardown do
    models.each { |model| model.instance_variable_set(:@vs_scaffolded, false) } # (registered for this test only: the tables go with it)
    VueScaffold::Paths.reset!
    TABLES.each { |table| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(table) } # (the tables went with the test)
  end

  def models = [ DdShelf, DdBookcase, DdBook, DdBookmark, DdStamp, DdTag, DdCover, DdReader ]

  def define_models
    return if Object.const_defined?(:DdShelf)
    model = ->(name, table, &body) { Object.const_set(name, Class.new(ApplicationRecord) { self.table_name = table; scaffold :private, :auditing; def to_label = name; class_eval(&body) if body }) }
    model.(:DdShelf, 'public.dd_shelves') { has_many :books, class_name: 'DdBook', foreign_key: :shelf_id, dependent: :destroy; has_many :tags, class_name: 'DdTag', foreign_key: :shelf_id }
    model.(:DdBookcase, 'public.dd_bookcases') { has_many :books, class_name: 'DdBook', foreign_key: :bookcase_id }
    model.(:DdBook, 'public.dd_books') do
      belongs_to :shelf, class_name: 'DdShelf', optional: true
      belongs_to :bookcase, class_name: 'DdBookcase', optional: true
      has_many :bookmarks, class_name: 'DdBookmark', foreign_key: :book_id, dependent: :nullify
      has_many :stamps, class_name: 'DdStamp', foreign_key: :book_id, dependent: :restrict_with_error
      has_many :covers, class_name: 'DdCover', foreign_key: :book_id   # (nothing declared: ON DELETE CASCADE)
      has_many :readers, class_name: 'DdReader', foreign_key: :book_id # (nothing declared: ON DELETE SET NULL)
    end
    model.(:DdBookmark, 'public.dd_bookmarks') { belongs_to :book, class_name: 'DdBook', optional: true }
    model.(:DdStamp, 'public.dd_stamps') { belongs_to :book, class_name: 'DdBook', optional: true }
    model.(:DdTag, 'public.dd_tags')
    model.(:DdCover, 'public.dd_covers') { belongs_to :book, class_name: 'DdBook', optional: true }
    model.(:DdReader, 'public.dd_readers') { belongs_to :book, class_name: 'DdBook', optional: true }
  end

  def deleted_entry(record) = VueScaffold::Audit.unscoped.find_by(item_type: record.class.name, item_id: record.id, event: 'deleted')

  test 'a :destroy child goes with the record (kept below it in the recycle bin); its :nullify children lose the link' do
    assert @shelf.destroy
    assert_not DdBook.exists?(@book.id)                                           # declared: it goes, though it has another parent
    assert_equal deleted_entry(@shelf).id, deleted_entry(@book).parent_id
    assert DdBookmark.exists?(@bookmark.id)
    assert_nil @bookmark.reload.book_id                                           # (a level down: nullified, as Rails would)
    assert DdTag.exists?(@tag.id)                                                 # nothing declared: stays
    assert_equal @shelf.id, @tag.reload.shelf_id
  end

  test 'a parent declaring nothing leaves its children: the database decides' do
    assert_raises(ActiveRecord::InvalidForeignKey) { @bookcase.destroy }          # (its foreign key restricts)
    assert DdBook.exists?(@book.id)
    @book.update!(bookcase: nil)
    assert @bookcase.reload.destroy
    assert DdBook.exists?(@book.id)
    assert_nil deleted_entry(@book)
  end

  test 'a restricted dependent, at any level, refuses the delete' do
    DdStamp.create!(name: 'Stamp', book: @book)
    assert_not @shelf.destroy
    assert_match(/stamps/, @shelf.errors.full_messages.join)
    assert DdShelf.exists?(@shelf.id)
    assert DdBook.exists?(@book.id)
    assert_equal @book.id, @bookmark.reload.book_id
    assert_not @book.reload.destroy                                                # (its own: the same)
  end

  test "children whose foreign key cascades go with it though nothing is declared: recorded, never lost unrecorded" do
    cover = DdCover.create!(name: 'Cover', book: @book)
    reader = DdReader.create!(name: 'Reader', book: @book)
    assert @book.destroy
    assert_not DdCover.exists?(cover.id)
    assert_equal deleted_entry(@book).id, deleted_entry(cover).parent_id          # (in the book's recycle-bin tree)
    assert DdReader.exists?(reader.id)                                            # SET NULL: the database's
    assert_nil reader.reload.book_id
    assert_nil deleted_entry(reader)
  end

  test "a user's delete is checked on the children the database would cascade into" do
    cover = DdCover.create!(name: 'Cover', book: @book)
    DdBook.define_method(:authorized_for?) { |_user, _permission = 'read', _options = {}| true }   # (books: the member's)
    DdCover.define_method(:authorized_for?) { |_user, _permission = 'read', _options = {}| false } # (covers: never)
    original = VueScaffold.method(:unruled_model?)
    VueScaffold.define_singleton_method(:unruled_model?) { |model| model != DdBook && original.call(model) }
    refused = VueScaffold::RequestContext.with_request_data(ip: '127.0.0.1', session: {}, user: data.member) { @book.destroy }
    assert_not refused
    assert_match(/would also delete Dd cover/, @book.errors.full_messages.join)
    assert DdCover.exists?(cover.id)
  ensure
    DdBook.send(:remove_method, :authorized_for?) if DdBook.method_defined?(:authorized_for?, false)
    DdCover.send(:remove_method, :authorized_for?) if DdCover.method_defined?(:authorized_for?, false)
    VueScaffold.define_singleton_method(:unruled_model?, original) if original
  end
end
