# Platform model: include into the host app's Language class
# (class Language < ApplicationRecord; include VueScaffold::Models::Language; end).
module VueScaffold::Models::Language
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    has_many :translations, primary_key: :code, foreign_key: :code, inverse_of: :language

    validates :code, presence: true, uniqueness: true

    after_create :create_translation_group

    after_commit :update_i18n_timestamp

  end

  class_methods do
    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = (user.is_a?(VueScaffold::User) && self.respond_to?(:authorized_query)) ? self.authorized_query(user) : self.unscoped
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

  private

  def create_translation_group
    pgroup = VueScaffold::Group.find_by(name: 'Translation: Adminstrators')
    translator_group = VueScaffold::Group.find_or_create_by(parent_id: pgroup.try(:id), name: "Translation: #{self.english_name}")
    translator_group.permissions.create(name: 'create', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'read', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'update', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'delete', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'expunge', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'recover', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    translator_group.permissions.create(name: 'recycle', item_type: 'VueScaffold::Language', item_id: self.id, permissible_self: true, permissible_descendants: true)
    VueScaffold::Language.set_available_locales
  end

  def update_i18n_timestamp
    Rails.cache.write('i18n/timestamp', Time.now.to_i)
  end
end
