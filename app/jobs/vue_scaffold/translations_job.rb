# Records a missing translation key (with its default text, if any) for each
# enabled language, so it can be translated in the admin UI.
class VueScaffold::TranslationsJob < ActiveJob::Base
  queue_as :default
  # one queued with what YAML won't load (before job_options: a record):
  # never will, so not tried again
  discard_on Psych::DisallowedClass

  def perform(code, key, options)
    if VueScaffold::Language.exists?(code: code)
      options = YAML.safe_load(options, permitted_classes: [Symbol], aliases: true)
      translations = []
      if options['default'].is_a?(String)
        value = options['default']
      elsif options['default'].is_a?(Array) && options['default'].first.is_a?(String)
        value = options['default'].first
      end
      if options.key?('count')
        translations << { code: code, key: "#{key}.one", value: value.try(:singularize) }
        translations << { code: code, key: "#{key}.other", value: value.try(:pluralize) }
      else
        translations << { code: code, key: key, value: value }
      end
      VueScaffold::Translation.seed!(translations)
    end
  end
end
