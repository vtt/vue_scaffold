require 'test_helper'

# The README's posts example, run as written (its code blocks read from the
# README): a custom "publish" permission that reaches translations, with the
# gem's permissions and with the app's own rules (scaffold :private).
module PostsExample
  README = File.read(File.expand_path('../../docs/actions.md', __dir__)) # (the documentation's page)
  SECTION = README[/^## Example: posts, translations and a publish permission.*?(?=^## )/m] or raise 'posts example not found'
  BLOCKS = SECTION.scan(/```ruby\n(.*?)```/m).flatten
  CONCERN = BLOCKS.find { |b| b.start_with?('# app/models/concerns/publishing.rb') }
  MODELS_WITH_PERMISSIONS, MODELS_PRIVATE = BLOCKS.select { |b| b.start_with?('# app/models/post.rb') }
  GRANTS = BLOCKS.find { |b| b.start_with?('# Writers:') }

  def self.load(models)
    Object.class_eval(CONCERN) unless Object.const_defined?(:Publishing)
    code = models.sub('class Post < ApplicationRecord', "class Post < ApplicationRecord\n  self.table_name = 'public.posts'")
                 .sub('class TranslatedPost < ApplicationRecord', "class TranslatedPost < ApplicationRecord\n  self.table_name = 'public.translated_posts'")
    Object.class_eval(code)
  end

  def self.included(base)
    base.setup do
      ActiveRecord::Base.connection.execute(<<~SQL)
        CREATE TABLE public.posts (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, title varchar NOT NULL, body text, author_id uuid,
          published_at timestamp(6), lock_version integer NOT NULL DEFAULT 0, created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
        CREATE TABLE public.translated_posts (id uuid PRIMARY KEY DEFAULT #{VueScaffold::AuditPartitions.uuidv7_sql}, post_id uuid NOT NULL REFERENCES public.posts(id),
          locale varchar NOT NULL, title varchar NOT NULL, body text, published_at timestamp(6), lock_version integer NOT NULL DEFAULT 0,
          created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
      SQL
      PostsExample.load(models)
      [ Post, TranslatedPost ].each { |model| model.reset_column_information; VueScaffold::Auditable.ensure_column(model) }
      VueScaffold::Paths.reset!
      VueScaffold::Model.clear_configs
    end
    base.teardown do
      %i[Post TranslatedPost].each do |name|
        next unless Object.const_defined?(name)
        Object.const_get(name).instance_variable_set(:@vs_scaffolded, false) # out of other tests' screens
        Object.send(:remove_const, name)
      end
      VueScaffold::Paths.reset!
      VueScaffold::Model.clear_configs
      %w[public.posts public.translated_posts].each { |t| ActiveRecord::Base.connection.schema_cache.clear_data_source_cache!(t) }
    end
  end

  def person(login) = VueScaffold::User.create!(login: login, name: login.capitalize, email: "#{login}@example.org", password: GemData::PASSWORD, enabled: true)
  def as(user) = (reset!; sign_in(user))
  def publish(model_path, record) = scaffold(:post, "/en/#{model_path}/#{record.id}/publish")
end

class PostsWithPermissionsTest < ScaffoldTestCase
  include PostsExample
  def models = PostsExample::MODELS_WITH_PERMISSIONS

  setup do
    @launch = Post.create!(title: 'Launch')
    @other = Post.create!(title: 'Other news')
    @launch_fr = TranslatedPost.create!(post: @launch, locale: 'fr', title: 'Lancement')
    @other_fr = TranslatedPost.create!(post: @other, locale: 'fr', title: 'Autres nouvelles')
    launch = @launch
    eval(PostsExample::GRANTS, binding) # the README's grants
    @writer = person('writer'); VueScaffold::Membership.create!(user: @writer, group: VueScaffold::Group.find_by!(name: 'Writers'), enabled: true)
    @editor = person('editor'); VueScaffold::Membership.create!(user: @editor, group: VueScaffold::Group.find_by!(name: 'Editors'), enabled: true)
    @translator = person('translator'); VueScaffold::Membership.create!(user: @translator, group: VueScaffold::Group.find_by!(name: 'Launch translators'), enabled: true)
  end

  test 'writers create and edit posts and translations, but do not publish' do
    as(@writer)
    assert_equal 201, scaffold(:post, '/en/posts', { title: 'Draft' }).status
    assert_equal @writer.id, Post.find_by!(title: 'Draft').author_id
    assert_equal 200, scaffold(:put, "/en/posts/#{@launch.id}", { title: 'Launch day', lock_version: @launch.lock_version }).status
    assert_equal 200, scaffold(:put, "/en/translated_posts/#{@launch_fr.id}", { title: 'Jour J', lock_version: @launch_fr.lock_version }).status
    assert_equal 403, publish('posts', @launch).status
    assert_equal 403, publish('translated_posts', @launch_fr).status
    assert_not @launch.reload.published?
    scaffold(:put, "/en/posts/#{@launch.id}", { published_at: Time.current, lock_version: @launch.reload.lock_version })
    assert_not @launch.reload.published? # not a form field: Edit cannot publish
  end

  test 'editors publish every post and every translation (descendants)' do
    as(@editor)
    assert_equal 200, publish('posts', @launch).status
    assert_equal 200, publish('translated_posts', @other_fr).status
    assert @launch.reload.published?
    assert @other_fr.reload.published?
    assert_equal 403, scaffold(:put, "/en/posts/#{@other.id}", { title: 'x', lock_version: @other.lock_version }).status # no update
  end

  test "the launch post's translators publish its translations, not the post, nor other posts' translations" do
    as(@translator)
    assert_equal 200, publish('translated_posts', @launch_fr).status
    assert @launch_fr.reload.published?
    assert_equal 403, publish('posts', @launch).status
    assert_equal 403, publish('translated_posts', @other_fr).status
    assert_not @other_fr.reload.published?
  end

  test 'publish works on marked rows, each checked again' do
    as(@translator)
    scaffold(:post, '/en/translated_posts/0/publish', { _batch_: [ { 'id' => @launch_fr.id }, { 'id' => @other_fr.id } ] })
    assert @launch_fr.reload.published?
    assert_not @other_fr.reload.published? # not theirs to publish
  end

  test 'the same checks in code' do
    assert @launch.authorized_for?(@editor, 'publish')
    assert_not @launch.authorized_for?(@translator, 'publish')
    assert_equal [ @launch_fr.id ], TranslatedPost.authorized_query(@translator, 'publish').ids
    assert_equal 2, TranslatedPost.authorized_query(@editor, 'publish').count
  end
end

class PostsPrivateTest < ScaffoldTestCase
  include PostsExample
  def models = PostsExample::MODELS_PRIVATE

  setup do
    @author = person('author')
    @reader = person('reader')
    @publisher = person('publisher')
    VueScaffold::Configuration.create!(name: 'post_publishers', category: 'json', value: [ 'publisher' ].to_json)
    @post = Post.create!(title: 'Draft', author: @author)
    @post_fr = TranslatedPost.create!(post: @post, locale: 'fr', title: 'Brouillon')
  end

  test 'the models use their own rules, not the gem permissions' do
    assert_not Post.include?(VueScaffold::Authorizable)
    assert_not TranslatedPost.include?(VueScaffold::Authorizable)
  end

  test 'authors handle their own posts and translations; others do not see drafts' do
    as(@author)
    assert_equal 201, scaffold(:post, '/en/posts', { title: 'Mine' }).status
    assert_equal 200, scaffold(:put, "/en/posts/#{@post.id}", { title: 'Draft 2', lock_version: @post.lock_version }).status
    nesting = { parent: 'Post', parent_id: @post.id, association: 'translated_posts' }
    assert_equal 201, scaffold(:post, '/en/translated_posts', { _nesting_: nesting, post_id: @post.id, locale: 'de', title: 'Entwurf' }).status
    assert_equal 403, publish('posts', @post).status
    as(@reader)
    assert_empty scaffold(:get, '/en/posts').body.dig('_scaffold_', 'items')
    assert_equal 403, scaffold(:put, "/en/posts/#{@post.id}", { title: 'hijack', lock_version: @post.reload.lock_version }).status
    assert_equal 403, scaffold(:post, '/en/translated_posts', { _nesting_: nesting, post_id: @post.id, locale: 'es', title: 'x' }).status
  end

  test 'publishers publish posts and their translations; then everyone reads them' do
    as(@publisher)
    assert_equal 200, publish('posts', @post).status
    assert_equal 200, publish('translated_posts', @post_fr).status
    assert @post.reload.published?
    assert @post_fr.reload.published?
    as(@reader)
    assert_equal [ @post.id ], scaffold(:get, '/en/posts').body.dig('_scaffold_', 'items').map { |row| row['id'] }
    assert_equal 403, publish('translated_posts', @post_fr).status
  end
end
