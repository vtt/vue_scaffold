# What users type is cleaned before a record is saved, whatever wrote it (a
# form, an import, a column hook, the console), so no value can carry a
# script, or a fake login form, to whoever sees it.
#
# - Editor columns (form_ui: :editor) keep the markup the editor makes
#   (headings, lists, tables, links, images, YouTube videos, colors and
#   alignment) and lose everything else: scripts, event handlers,
#   javascript: and non-image data: links, forms, <style>, positioning
#   styles, frames from other sites.
# - Every other string or text column (arrays of them too) holds plain text:
#   its markup is removed.
#
#   'Tom & Jerry'                  -> 'Tom & Jerry'   (text stays as typed)
#   'a < b'                        -> 'a < b'
#   '<b>Bold</b> name'             -> 'Bold name'
#   '<<b>script>x<</b>/script>'    -> 'x'             (until no markup is left)
#
# Left as they are: files (form_ui: :file), JSON, passwords and the model's
# secrets (digests, tokens); and what an import restores (the encrypted file
# holds values as they were saved). The client sanitizes what it renders as well
# (sanitize.js).
module VueScaffold::SafeHtml
  extend ActiveSupport::Concern

  KEPT_UIS = %w[file json password].freeze
  EDITOR_TAGS = %w[p br strong b em i u s strike del a ul ol li h1 h2 h3 h4 h5 h6 blockquote code pre hr img iframe
                   div span table thead tbody tfoot tr th td colgroup col sub sup mark].freeze
  EDITOR_ATTRIBUTES = %w[href target rel src alt title width height class style colspan rowspan colwidth start type
                         data-youtube-video allow allowfullscreen frameborder].freeze
  VIDEO_SRC = %r{\Ahttps://(www\.)?(youtube\.com|youtube-nocookie\.com)/embed/}

  included do
    before_validation :vs_clean_text
    before_save :vs_clean_text # (saves that skip validation, too)
  end

  # The text without markup: markup that only appears once some is removed
  # goes as well.
  def self.plain(value)
    return value unless value.is_a?(String) && value.include?('<')
    10.times do
      text = Loofah.html5_fragment(value).text(encode_special_chars: false)
      return text if text == value
      value = text
    end
    value.delete('<>') # (still nested: no tags at all)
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
    fragment.to_html
  end

  class_methods do
    # { column => :plain | :editor } for the string and text columns
    def vs_text_columns
      VueScaffold::Model::TEXT_COLUMNS.compute_if_absent(name) do
        declared = ((vs_config rescue nil) || {}).deep_stringify_keys['columns'] || {} # (as declared: the normalized config is built per request)
        secrets = vs_secret_columns
        columns_hash.each_with_object({}) do |(name, column), result|
          next unless %i[string text citext].include?(column.type)
          next if secrets.include?(name) || (column.respond_to?(:virtual?) && column.virtual?)
          ui = (declared[name].is_a?(Hash) && declared[name]['form_ui']).to_s
          next if KEPT_UIS.include?(ui)
          result[name] = ui == 'editor' ? :editor : :plain
        end.freeze
      end
    end
  end

  private

  def vs_clean_text
    return if VueScaffold::Serialization.importing? # (an encrypted export: as it was saved)
    self.class.vs_text_columns.slice(*changed).each do |col, kind|
      value = self[col]
      clean = ->(v) { VueScaffold::SafeHtml.send(kind, v) }
      self[col] = value.is_a?(Array) ? value.map(&clean) : clean.(value)
    end
  end
end
