# Platform model: the behaviour of VueScaffold::Language
# (app/models/vue_scaffold/language.rb includes it).
module VueScaffold::Models::Language
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    has_many :translations, primary_key: :code, foreign_key: :code, inverse_of: :language, dependent: :destroy

    validates :code, presence: true, uniqueness: true

    after_create :create_translation_group

    after_commit :update_i18n_timestamp

  end

  class_methods do
    # changed on another node (replication): every process here loads again
    def vs_on_replicated(_changes) = VueScaffold::Translations.changed!

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.respond_to?(:authorized_query) ? self.authorized_query(user) : self.unscoped # (visitors too: their rules, never every record)
      query = query.reorder('code, english_name')
      query = query.where("CONCAT(code, ':', english_name) ILIKE ?", "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, Arel.sql("CONCAT(code, ':', english_name)"))
    end

    def set_available_locales
      I18n.available_locales = nil
      locales = I18n.available_locales
      I18n.available_locales = VueScaffold::Language.where(enabled: true).reorder(:code).pluck(:code).map(&:to_sym).push(I18n.default_locale).uniq & locales
    end

    def vs_config
      {
        menu: [
          { name: 'maintenance.i18n', parent: 'maintenance', i18n: 'menu.i18n', label: 'Internationalization', icon: 'fa-globe-americas', order: 300 },
          { name: 'maintenance.i18n.languages', parent: 'maintenance.i18n', i18n: 'activerecord.models.language,2', label: 'Languages', icon: 'fa-flag', order: 100 }
        ],
        create: {
          columns: [ :code, :name, :english_name, :enabled ]
        },
        update: {
          columns: [ :code, :name, :english_name, :enabled ]
        },
        list: {
          columns: [ :code, :name, :english_name, :enabled, :translations ]
        },
        show: {
          columns: [ :id, :code, :name, :english_name, :enabled, :translations ]
        },
        columns: {
          code: { css_class: 'vs-center' }
        },
        sorting: { code: :asc }
      }
    end
  end

  def to_label
    "#{self.code} : #{self.english_name}"
  end

  # the group the languages' translator groups go under, when the app has it
  TRANSLATION_ADMINISTRATORS = 'Translation: Administrators'

  private

  # A new language gets its translators' group, "Translation: <English
  # name>": its own language and translations to edit and comment on, the
  # dashboard and the help. It goes under the app's "Translation:
  # Administrators" group when there is one (which gets comment on every
  # language, the dashboard and help too: a child group never holds more
  # than its parent).
  def create_translation_group
    pgroup = VueScaffold::Group.find_by(name: TRANSLATION_ADMINISTRATORS)
    if pgroup
      pgroup.grant_site_permissions!
      pgroup.grant_comment_permission!(VueScaffold::Language)
    end
    translator_group = VueScaffold::Group.find_or_create_by(parent_id: pgroup.try(:id), name: "Translation: #{self.english_name}")
    translator_group.grant_site_permissions!
    translator_group.grant_comment_permission!(VueScaffold::Language, self)
    translator_group.permissions.create(name: 'create', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'read', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'update', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'delete', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'expunge', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'recover', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'recycle', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    VueScaffold::Language.set_available_locales
  end

  def update_i18n_timestamp = VueScaffold::Translations.changed!
end
