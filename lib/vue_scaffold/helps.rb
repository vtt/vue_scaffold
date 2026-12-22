# The help pages shipped as files, kept in the Help table (VueScaffold::Help):
# the gem's (config/helps), then the app's (config.help_paths, its
# config/helps by default; a page of the same name replaces the gem's).
#
#   config/helps/en/vs.scaffold.html     the page (English: its title and content)
#   config/helps/vi/vs.scaffold.html     the same page in Vietnamese (title and content only)
#
# A page is front matter, then HTML:
#
#   ---
#   title: Screens
#   parent: vs.using           # another page's name (none: the top level)
#   order: 20
#   icon: fa-table
#   access: signed_in          # granted (only who is granted it), signed_in, everyone
#   role: 0                    # the least group role who sees it
#   target: VueScaffold::User  # a screen: shown only to who may open it (its list)
#   hide_empty: true           # a section: not listed when none of its pages show
#   ---
#   <p>...</p>
#
# English is the page itself; each other language's file is one of its
# translations (VueScaffold::HelpTranslation: its title and content there,
# for a language the app has), shown in that language, English where there
# is none. Links between pages: <a href="#help:vs.audits">.
#
# Loading (sync!, at boot as the menus are, and bin/rails vue_scaffold:helps),
# for each page, and on its own for each of its translations:
# - missing: created
# - as last loaded (nobody edited it since): brought up to date
# - edited by someone: left as it is (FORCE: replaced too)
# Each remembers what it was loaded as (data["vs_help"]: a digest). A page
# made by hand (none) is never touched, nor are its translations.
module VueScaffold::Helps
  GEM_PATH = File.expand_path('../../config/helps', __dir__)
  DEFAULT_LOCALE = 'en'
  FIELDS = %w[parent order icon access role target hide_empty].freeze

  Page = Struct.new(:name, :meta, :title, :content, :i18n, keyword_init: true)

  module_function

  # Runs sync! when the application boots, except in rake tasks (they call it
  # themselves), in tests, or when turned off (config.sync_helps = false).
  def sync_at_boot
    return unless VueScaffold.config.sync_helps
    return if Rails.env.test? || (defined?(Rake.application) && Rake.application.top_level_tasks.any?)
    sync!
  rescue ActiveRecord::NoDatabaseError
    nil
  rescue ActiveRecord::ActiveRecordError, PG::Error, ArgumentError => e
    Rails.logger.warn("vue_scaffold: help pages not loaded (#{e.class}: #{e.message})")
  end

  def paths
    extra = VueScaffold.config.help_paths
    extra = [ Rails.root.join('config/helps') ] if extra.nil?
    [ GEM_PATH, *Array(extra).map(&:to_s) ].uniq.select { |dir| File.directory?(dir) }
  end

  # every page, by name (a later directory's replacing an earlier one's)
  def pages(dirs = paths)
    pages = {}
    dirs.each do |dir|
      Dir[File.join(dir, DEFAULT_LOCALE, '*.html')].each do |file|
        meta, content = read(file)
        name = File.basename(file, '.html')
        i18n = {}
        Dir[File.join(dir, '*', "#{name}.html")].each do |other|
          locale = File.basename(File.dirname(other))
          next if locale == DEFAULT_LOCALE
          other_meta, other_content = read(other)
          i18n[locale] = { 'title' => other_meta['title'].to_s, 'content' => other_content }
        end
        pages[name] = Page.new(name: name, meta: meta, title: meta['title'].to_s, content: content, i18n: i18n)
      end
    end
    pages
  end

  # [front matter, HTML]
  def read(file)
    text = File.read(file, encoding: 'UTF-8')
    return [ {}, text.strip ] unless text.start_with?("---\n")
    _, front, body = text.split(/^---\s*$\n?/, 3)
    meta = YAML.safe_load(front.to_s) || {}
    raise ArgumentError, "#{file}: front matter is not a mapping" unless meta.is_a?(Hash)
    [ meta.transform_keys(&:to_s), body.to_s.strip ]
  end

  # what a page holds that a person may edit, as one digest
  def digest(title, content, meta = {})
    Digest::SHA256.hexdigest([ title.to_s, content.to_s, meta.slice(*FIELDS).sort.to_json ].join("\u0000"))
  end

  def attributes(page, parent_id)
    meta = page.meta
    { parent_id: parent_id, title: page.title, content: page.content,
      icon: meta['icon'], order: meta['order'].to_i, target: meta['target'].presence,
      access: VueScaffold::Visibility.level(meta['access'] || :signed_in), role: meta['role'].to_i }
  end

  # the page's own values as they now are, for its digest
  def current(help)
    meta = { 'parent' => help.parent&.name, 'order' => help.order, 'icon' => help.icon,
             'access' => help.access, 'role' => help.role, 'target' => help.target, 'hide_empty' => help.data.to_h['hide_empty'] || nil }
    digest(help.title, help.content, meta)
  end

  # the page's file values, for its digest (as current reads them back: its
  # HTML as saving leaves it, VueScaffold::SafeHtml, else the sanitizer's
  # changes would read as someone's edit and the page never follow its file)
  def loaded(page)
    attrs = saved(VueScaffold::Help, attributes(page, nil))
    meta = { 'parent' => page.meta['parent'].presence, 'order' => attrs[:order], 'icon' => attrs[:icon],
             'access' => attrs[:access], 'role' => attrs[:role], 'target' => attrs[:target], 'hide_empty' => page.meta['hide_empty'] || nil }
    digest(attrs[:title], attrs[:content], meta)
  end

  # attributes as a save leaves them (the HTML columns sanitized)
  def saved(klass, attrs)
    VueScaffold::SafeHtml.clean_columns(klass, attrs)
  end

  # Creates the missing pages, brings the unedited ones up to date (force:
  # the edited ones too). Returns { created: [...], updated: [...], kept: [...] }.
  def sync!(force: false, dirs: paths)
    result = { created: [], updated: [], kept: [] }
    return result unless 'VueScaffold::Help'.safe_constantize&.table_exists?
    all = pages(dirs)
    ordered(all).each do |page|
      parent_id = page.meta['parent'].presence && VueScaffold::Help.unscoped.where(name: page.meta['parent']).pick(:id)
      wanted = loaded(page)
      help = VueScaffold::Help.unscoped.find_by(name: page.name)
      if help.nil?
        help = VueScaffold.trusted_write { VueScaffold::Help.create!(attributes(page, parent_id).merge(name: page.name, data: data_for(page, {}, wanted))) }
        result[:created] << page.name
      elsif help.data.to_h['vs_help'].blank? # (made by hand: never touched, nor its translations)
        result[:kept] << page.name
        next
      elsif help.data.to_h['vs_help'] == wanted
        nil
      elsif force || help.data.to_h['vs_help'] == current(help) # (as loaded last: nobody edited it)
        VueScaffold.trusted_write { help.update!(attributes(page, parent_id).merge(data: data_for(page, help.data.to_h, wanted))) }
        result[:updated] << page.name
      else
        result[:kept] << page.name
      end
      sync_translations(help, page, force, result)
    end
    Rails.logger.info("vue_scaffold: help pages: #{result.map { |k, v| "#{v.size} #{k}" }.join(', ')}") if result.values.any?(&:any?)
    result
  end

  # a shipped page's translations, each on its own (only into languages the
  # app has: VueScaffold::Language)
  def sync_translations(help, page, force, result)
    return if page.i18n.empty? || !VueScaffold::HelpTranslation.table_exists?
    codes = VueScaffold::Language.unscoped.where(code: page.i18n.keys).pluck(:code)
    page.i18n.slice(*codes).each do |code, text|
      wanted = saved(VueScaffold::HelpTranslation, text).then { |t| digest(t['title'], t['content']) } # (as saved: see loaded)
      label = "#{page.name} (#{code})"
      row = help.translations.find_by(code: code)
      if row.nil?
        VueScaffold.trusted_write { help.translations.create!(code: code, title: text['title'], content: text['content'], data: { 'vs_help' => wanted }) }
        result[:created] << label
      elsif row.data.to_h['vs_help'] == wanted
        next
      elsif force || row.data.to_h['vs_help'] == digest(row.title, row.content) # (as loaded last: nobody edited it)
        VueScaffold.trusted_write { row.update!(title: text['title'], content: text['content'], data: row.data.to_h.merge('vs_help' => wanted)) }
        result[:updated] << label
      else
        result[:kept] << label
      end
    end
  end

  def data_for(page, data, wanted)
    data = data.merge('vs_help' => wanted)
    page.meta['hide_empty'] ? data.merge('hide_empty' => true) : data.except('hide_empty')
  end

  # parents before their children
  def ordered(all)
    depth = ->(page, seen = []) { (parent = all[page.meta['parent'].to_s]) && !seen.include?(parent.name) ? 1 + depth.(parent, seen + [ page.name ]) : 0 }
    all.values.sort_by { |page| [ depth.(page), page.meta['order'].to_i, page.name ] }
  end
end
