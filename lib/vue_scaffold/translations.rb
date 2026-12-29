# Database-backed translations for the platform.
#
# Locale files are imported into the translations table (rows nobody edited
# follow the files when they change), translations edited in the database
# are merged back over them, and every key looked up that is
# missing is recorded (VueScaffold::TranslationsJob) so it can be translated
# in the admin UI. A missing key renders as ":full.key", falling back to the
# default locale first.
module VueScaffold::Translations
  # Per-locale memo of known keys (nil = missing) plus :timestamp, the time
  # translations were last merged from the database (cache version for
  # translated scaffold configs).
  CACHE = { timestamp: Time.now.to_i }

  module_function

  # Installs the I18n hooks (done once at boot by the engine).
  def install!
    ::I18n::Backend::Simple.include(::I18n::Backend::Flatten)
    ::I18n::Backend::Simple.prepend(BackendHook)
    ::I18n.exception_handler = MissingHandler.new
  end

  def timestamp = CACHE[:timestamp]

  # The shared version of the translations and enabled languages (the app's
  # cache: every process on the node reads the same). A save here
  # (after_commit) or one replicated from another node (vs_on_replicated)
  # writes a new one (changed!); each process, on its next request, cable
  # command or job (prepare!), sees it differ from the one it last loaded and
  # loads again: the languages offered and the translations. Reading never
  # writes it (no process sets the others off again). Missing (the cache
  # cleared): the latest change in the database, so each process loads once.
  VERSION_KEY = 'i18n/timestamp'

  def changed! = Rails.cache.write(VERSION_KEY, Process.clock_gettime(Process::CLOCK_REALTIME, :microsecond))

  def version
    Rails.cache.fetch(VERSION_KEY) do
      [ VueScaffold::Translation.unscoped.maximum(:updated_at), VueScaffold::Language.unscoped.maximum(:updated_at) ].compact.max.then { |at| at ? (at.to_r * 1_000_000).to_i : 0 }
    end
  end

  # Called per request, cable command and job: the first time, import locale
  # files and merge the database over them; afterwards, when the shared
  # version changed, the languages and the translations loaded afresh.
  def prepare!
    current = version # (before loading: a change made meanwhile is loaded next time)
    return if CACHE['init'] && CACHE[:version] == current
    if CACHE['init']
      reload!
    else
      VueScaffold::Language.set_available_locales
      to_database
      from_database # after to_database, so the cache also knows imported keys
    end
    CACHE['init'] = true
    CACHE[:version] = current
  end

  # The translations afresh: the locale files, then the database over them,
  # into a new backend put in place at once (a request meanwhile reads the
  # old one, never one half loaded). Merging into the one there only adds:
  # a translation deleted or emptied elsewhere stayed in every process until
  # it restarted (a stray row, deleted, kept a label failing).
  # Every language's files are loaded (I18n loads only the locales offered as
  # it loads: one enabled since would have none), then the languages offered
  # narrowed to the enabled ones again.
  def reload!
    I18n.available_locales = nil
    old = I18n.backend
    if old.instance_of?(::I18n::Backend::Simple)
      fresh = ::I18n::Backend::Simple.new
      fresh.eager_load!
      from_database(fresh)
      I18n.backend = fresh
    else # (an app's own backend: reloaded in place)
      old.reload!
      old.eager_load!
      from_database(old)
    end
  ensure
    VueScaffold::Language.set_available_locales
  end

  # the job that records key, if it's missing (once: every process looks up
  # the same keys, the shared cache says one has). Best effort: a lookup never
  # fails for it. A queue that can't take jobs yet (a new database: db:migrate
  # boots the app before the jobs table exists) leaves it to a later process,
  # with recording off for this one (one failure logged, not one a key). In
  # a savepoint: a lookup inside a transaction (a migration's, db:seed's)
  # loses only the job's insert, never the transaction (PostgreSQL aborts a
  # transaction at its first failed statement; a savepoint rolls back alone).
  def record_missing(key, options)
    return if @recording_off
    cache_key = "vue_scaffold/missing_translation/#{I18n.default_locale}/#{key}"
    return unless Rails.cache.write(cache_key, true, unless_exist: true, expires_in: 1.day)
    ActiveRecord::Base.transaction(requires_new: true) do
      VueScaffold::TranslationsJob.set(wait: 1.minute).perform_later(I18n.default_locale.to_s, key.to_s, YAML.dump(job_options(options)))
    end
  rescue ActiveRecord::ActiveRecordError, *(ActiveJob::EnqueueError if defined?(ActiveJob::EnqueueError)) => e # (named only when loaded: a NameError here hid the error)
    @recording_off = true
    Rails.cache.delete(cache_key) if cache_key
    Rails.logger.warn("[VueScaffold::Translations] not recording translations in this process: #{e.class}: #{e.message.lines.first&.strip}")
  end

  def check_missing(locale, key, options)
    scope = options['scope']
    key = "#{Array(scope).join('.')}.#{key}" if scope # (a scope may be one Symbol: :'number.human.storage_units')
    CACHE[locale.to_sym] ||= {}
    return if key.to_s.length == 0 || CACHE[locale.to_sym].key?(key.to_sym)
    CACHE[locale.to_sym][key.to_sym] = nil
    # recorded once (every process finds the same keys missing: one job for
    # them all, the shared cache says so), a minute on (a scheduled job: in
    # time order with the others, never ahead of them all as a job for now is)
    record_missing(key, options)
    if options['default'].is_a?(Array)
      # Work on a copy: options['default'] is the caller's array, and Rails 7.1+
      # ends it with a sentinel it needs back to humanize missing labels.
      defaults = options['default'].dup
      if defaults.first.is_a?(String)
        CACHE[locale.to_sym][key.to_sym] = defaults.first
      elsif defaults.count > 0
        k = defaults.shift
        check_missing(locale, k, options.merge('default' => defaults)) if k.is_a?(Symbol)
      end
    elsif options['default'].is_a?(String)
      CACHE[locale.to_sym][key.to_sym] = options['default']
    end
  end

  # What the job needs of a lookup's options: its default text and whether
  # it counts (its .one and .other). Never the rest: a validation message's
  # are the record itself (object:, base:), which the job won't load
  # (YAML.safe_load) and needn't
  def job_options(options)
    plain = ->(value) { value.is_a?(String) || value.is_a?(Symbol) }
    default = options['default']
    default = default.is_a?(Array) ? default.select(&plain) : (default if plain.(default))
    { 'default' => default, 'count' => (1 if options.key?('count')) }.compact
  end

  def to_database
    I18n.backend.load_translations if I18n.backend.translations.count == 0
    I18n.backend.translations.keys.each do |locale|
      next unless VueScaffold::Language.exists?(code: locale)
      data = []
      I18n.backend.flatten_translations(locale, I18n.backend.translations[locale], nil, nil).each do |key, value|
        data << { code: locale, key: key, value: value } if value.is_a?(String)
      end
      VueScaffold::Translation.seed!(data) # (existing keys left as they are)
      refresh_untouched(locale, data)
    end
  end

  # Rows nobody edited (still as imported: created_at = updated_at) follow
  # the locale files when these change (a gem update with better wording);
  # a translator's edit (a later updated_at) stays and overrides the file.
  def refresh_untouched(locale, data)
    untouched = VueScaffold::Translation.unscoped.where(code: locale).where('created_at = updated_at').pluck(:key, :value).to_h
    now = Time.current
    data.each do |row|
      key = row[:key].to_s # (flattened keys are Symbols)
      next unless untouched.key?(key) && untouched[key] != row[:value]
      VueScaffold::Translation.unscoped.where(code: locale, key: key).where('created_at = updated_at')
                              .update_all(value: row[:value], created_at: now, updated_at: now)
    end
  end

  def from_database(backend = I18n.backend)
    VueScaffold::Language.unscoped.where(enabled: true).pluck(:code).each do |code|
      CACHE[code.to_sym] = {}
      VueScaffold::Translation.unscoped.where(code: code).pluck(:key, :value).each do |key, value|
        CACHE[code.to_sym][key.to_sym] = value
        backend.translations.deep_merge!(key.split('.').unshift(code).map(&:to_sym).reverse.inject(value) { |x, y| { y => x } }) if value
      end
    end
    CACHE[:timestamp] = [ Time.now.to_i, CACHE[:timestamp] + 1 ].max # (the scaffold configs' cache version: never the same twice)
  end

  class MissingHandler < ::I18n::ExceptionHandler
    def call(exception, locale, key, options)
      if exception.is_a?(::I18n::MissingTranslation)
        # fall back to the default locale if possible
        scope = options[:scope] || options['scope']
        default_value = key
        default_value = "#{scope.join('.')}.#{default_value}" if scope
        if locale.to_s != I18n.default_locale.to_s
          I18n.t(key, **options.symbolize_keys.merge(locale: I18n.default_locale, default: ":#{default_value}"))
        else
          ":#{default_value}"
        end
      else
        super
      end
    end
  end

  module BackendHook
    def translate(locale, key, options = {})
      VueScaffold::Translations.check_missing(locale, key, options.stringify_keys) unless options[:skip_missing]
      super
    end
  end
end
