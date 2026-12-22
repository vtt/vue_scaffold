# HTML columns are sanitized before a record is saved, whatever wrote it (a
# form, a column hook, the console): editor columns (form_ui: :editor) and
# columns declared `html: true` (columns: { value: { html: true } }: the
# gem's translations, '<br>') keep the markup the editor makes (headings,
# lists, tables, links, images, YouTube videos, colors and alignment, the
# editor's own classes) and lose everything else: scripts, event handlers,
# javascript: and non-image data: links, forms and inputs, <style>,
# positioning and the app's layout classes, frames from other sites.
#
# Every other column holds text as typed ('John <john@example.com>',
# '<b>x</b>'): it is never changed, and is escaped wherever it is shown
# (the client shows it as text; HTML the server builds escapes it with
# ERB::Util.h). What an import restores is left as it was saved (the
# encrypted file). The client sanitizes the HTML it renders as well
# (sanitize.js).
module VueScaffold::SafeHtml
  extend ActiveSupport::Concern

  EDITOR_TAGS = %w[p br strong b em i u s strike del a ul ol li h1 h2 h3 h4 h5 h6 blockquote code kbd pre hr img iframe
                   div span table thead tbody tfoot tr th td colgroup col sub sup mark].freeze
  EDITOR_ATTRIBUTES = %w[href target rel src alt title width height class style colspan rowspan colwidth start type
                         data-youtube-video allow allowfullscreen frameborder].freeze
  VIDEO_SRC = %r{\Ahttps://(www\.)?(youtube\.com|youtube-nocookie\.com)/embed/}
  # the classes editor content may carry: what the editor makes (headings,
  # tables, code languages), Bulma's text helpers and Font Awesome's icons
  # (<i class="fas fa-bars">: the help pages show the app's buttons); never
  # the app's layout classes (modal is-active, is-overlay: a page drawn over the app)
  EDITOR_CLASSES = /\A(title|subtitle|is-[1-7]|table|is-(bordered|striped|narrow|fullwidth|hoverable)|notification|box|content|tag|tags|
                     is-(info|success|warning|danger|primary|link|light|dark|small|medium|large)|has-text-[a-z-]+|has-background-[a-z-]+|
                     language-[\w+#-]+|fa[srb]?|fa-[a-z0-9-]+)\z/x

  included do
    before_validation :vs_clean_text
    before_save :vs_clean_text # (saves that skip validation, too)
  end

  # The editor's markup, and nothing that runs.
  def self.editor(value)
    return value unless value.is_a?(String) && value.include?('<')
    fragment = Loofah.html5_fragment(value)
    fragment.css('script, style, noscript, template').each(&:remove)
    scrubber = Rails::HTML::PermitScrubber.new
    scrubber.tags = EDITOR_TAGS
    scrubber.attributes = EDITOR_ATTRIBUTES
    fragment.scrub!(scrubber)
    fragment.css('iframe').each { |node| node.remove unless node['src'].to_s.match?(VIDEO_SRC) }
    fragment.css('a[target]').each { |node| node['rel'] = 'noopener noreferrer' }
    fragment.css('[class]').each do |node|
      classes = node['class'].split.grep(EDITOR_CLASSES)
      classes.empty? ? node.remove_attribute('class') : node['class'] = classes.join(' ')
    end
    # no pulling a block over the page (negative margins) or sizing it to the window
    fragment.css('[style]').each do |node|
      style = node['style'].split(';').reject { |d| d =~ /\A\s*margin[\w-]*\s*:.*-/i || d =~ /\d\s*(vw|vh|vmin|vmax)\b/i }.join(';')
      style.strip.empty? ? node.remove_attribute('style') : node['style'] = style
    end
    html = fragment.to_html
    html == Loofah.html5_fragment(value).to_html ? value : html # nothing removed: as typed (entities untouched)
  end

  class_methods do
    # the string and text columns that hold HTML (editor, html: true)
    def vs_text_columns
      VueScaffold::Model::TEXT_COLUMNS.compute_if_absent(name) do
        declared = (vs_config || {}).deep_stringify_keys['columns'] || {} # (as declared: the normalized config is built per request)
        secrets = vs_secret_columns
        columns_hash.each_with_object([]) do |(name, column), result|
          next unless %i[string text citext].include?(column.type)
          next if secrets.include?(name) || (column.respond_to?(:virtual?) && column.virtual?)
          options = declared[name].is_a?(Hash) ? declared[name] : {}
          result << name if options['form_ui'].to_s == 'editor' || options['html']
        end.freeze
      end
    end
  end

  # attributes for a write that skips callbacks (update_columns): its HTML
  # columns sanitized
  def self.clean_columns(klass, attributes)
    return attributes unless klass.respond_to?(:vs_text_columns) && !VueScaffold::Serialization.importing?
    columns = klass.vs_text_columns
    attributes.to_h do |name, value|
      next [ name, value ] unless columns.include?(name.to_s)
      [ name, value.is_a?(Array) ? value.map { |v| editor(v) } : editor(value) ]
    end
  end

  private

  def vs_clean_text
    return if VueScaffold::Serialization.importing? # (an encrypted export: as it was saved)
    (self.class.vs_text_columns & changed).each do |col|
      value = self[col]
      self[col] = value.is_a?(Array) ? value.map { |v| VueScaffold::SafeHtml.editor(v) } : VueScaffold::SafeHtml.editor(value)
    end
  end
end
