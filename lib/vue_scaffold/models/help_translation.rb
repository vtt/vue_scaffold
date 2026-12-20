# Platform model: the behaviour of VueScaffold::HelpTranslation
# (app/models/vue_scaffold/help_translation.rb includes it).
#
# A help page in another language: its title and content there (English is
# the page itself). Edited from the page's Translations; who may edit the
# page (a grant on it with its descendants) may edit these. One shipped as
# a file (config/helps/<code>/) remembers what it was loaded as
# (data["vs_help"]), so an edit is kept and an unedited one follows the
# file (VueScaffold::Helps), each language on its own.
module VueScaffold::Models::HelpTranslation
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing

    belongs_to :help, class_name: 'VueScaffold::Help', inverse_of: :translations
    belongs_to :language, class_name: 'VueScaffold::Language', primary_key: :code, foreign_key: :code, inverse_of: false

    validates :code, uniqueness: { scope: :help_id }
    validate { errors.add(:language, I18n.t('menu.errors.help_default_locale')) if code.to_s == VueScaffold::Helps::DEFAULT_LOCALE } # (the page's own)
  end

  class_methods do
    def vs_config
      {
        create: { columns: [ :help, :language, :title, :content ] },
        update: { columns: [ :help, :language, :title, :content ] },
        list: { columns: [ :language, :title ], permissions: false },
        show: { columns: [ :id, :help, :language, :title, :content ] },
        columns: {
          language: { css_class: 'vs-center', sort_sql: 'languages.code', search_sql: 'languages.code' },
          content: { css_class: 'vs-wrap', form_ui: :editor }
        },
        includes: :language,
        sorting: { code: :asc }
      }
    end
  end

  def to_label = "#{help&.to_label} (#{code})"

  # List/show/form column values used by the scaffold (run inside VueScaffold::Handler).
  module ScaffoldColumns
    def help_translation_language_column(record, config)
      { style: nil, value: record.language.try(:code) }
    end
  end
end
