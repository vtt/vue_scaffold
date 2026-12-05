# Platform model: the behaviour of VueScaffold::Translation
# (app/models/vue_scaffold/translation.rb includes it).
module VueScaffold::Models::Translation
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Commentable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    belongs_to :language, primary_key: :code, foreign_key: :code, inverse_of: :translations

    validates :key, uniqueness: { scope: [ :code ] }

    after_commit :update_i18n_timestamp

  end

  class_methods do
    def vs_download_actions = %w[download] # (the YAML file, a link the browser opens)

    # the YAML download of all translations: admins (menu and download)
    def download_authorized_for?(user, record = nil, options = {})
      user.try(:admin)
    end

    def to_label(user = nil, filter = nil, offset = nil, count = nil)
      query = self.respond_to?(:authorized_query) ? self.authorized_query(user) : self.unscoped # (visitors too: their rules, never every record)
      query = query.joins(:language).reorder('languages.code, key')
      query = query.where("CONCAT(languages.code, ':', key) ILIKE ?", "%#{filter}%") if filter
      query = query.offset(offset) if offset
      query = query.limit(count) if count
      query.pluck(:id, Arel.sql("CONCAT(languages.code, ':', key)"))
    end

    def to_yaml(locale, savefile = false)
      translations = VueScaffold::Translation.where(code: locale).reorder(:key)
      output = nil
      if translations.count > 0
        h = to_deep_hash(translations.map { |t| [ t.key, t.value ] }.to_h)
        output = { locale => h }.to_yaml
        File.write("config/locales/#{locale.to_s}.yml", output) if savefile
      end
      output
    end

    def to_deep_hash(hash)
      hash.inject({}) do |deep_hash, (key, value)|
        keys = key.to_s.split('.').reverse
        leaf_key = keys.shift
        key_hash = keys.inject({leaf_key.to_sym => value}) { |hash, key| {key.to_sym => hash} }
        deep_merge!(deep_hash, key_hash)
        deep_hash
      end
    end

    def deep_merge!(hash1, hash2)
      merger = proc { |key, v1, v2| Hash === v1 && Hash === v2 ? v1.merge(v2, &merger) : v2 }
      hash1.merge!(hash2, &merger)
    end

    # Translations are bulk-imported with identical timestamps; code + key is
    # unique, so ties sort the same everywhere regardless of generated ids.
    def vs_sort_tie_breakers
      [ { 'created_at' => 'asc' }, { 'code' => 'asc' }, { 'key' => 'asc' }, { 'id' => 'asc' } ]
    end

    def vs_config
      {
        menu: [
          { name: 'maintenance.i18n.translations', parent: 'maintenance.i18n', i18n: 'activerecord.models.translation,2', label: 'Translations', icon: 'fa-font', order: 200 },
          { name: 'maintenance.i18n.translations.download', parent: 'maintenance.i18n.translations', action: 'download', i18n: 'menu.download', label: 'Download YAML file', icon: 'fa-download', order: 100, display: 2, history: false }
        ],
        create: {
          columns: [ :language, :key, :value ]
        },
        update: {
          columns: [ :language, :key, :value ]
        },
        list: {
          columns: [ :language, :key, :value ]
        },
        show: {
          columns: [ :id, :language, :key, :value ]
        },
        columns: {
          language: { css_class: 'vs-center', sort_sql: 'languages.code', search_sql: 'languages.code' },
          key: { css_class: 'vs-tight' },
          value: { html: true } # some translations carry markup ('<br>'): kept by the editor's rules (SafeHtml)
        },
        includes: :language
      }
    end
  end

  def to_label
    "#{self.code} : #{self.key}"
  end

  private

  def update_i18n_timestamp
    Rails.cache.write('i18n/timestamp', Time.now.to_i)
  end

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def translation_language_column(record, config)
      { style: nil, value: record.language.try(:code) }
    end
  end
end
