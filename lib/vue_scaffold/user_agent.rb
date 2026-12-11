# What a browser's User-Agent says of the device it runs on: its browser and
# major version, its system and version, and its kind (phone, tablet,
# computer). For people to read (a remembered device's name, the audit
# trail's sign-ins), not to decide anything by: a User-Agent is whatever the
# browser chooses to send.
#
#   VueScaffold::UserAgent.describe(agent)
#   # => { 'browser' => 'Chrome 131', 'system' => 'Android 14', 'kind' => 'phone', 'label' => 'Chrome 131 on Android 14 (phone)' }
#   VueScaffold::UserAgent.describe(agent, hints)   # the browser's client hints (frontend/passkeys.js deviceHints) first
#   # => 'Edge 158 on Windows 11 (computer)', 'Brave 158 on Android 14 · Pixel 8 (phone)'
#
# Client hints, where the browser gives them (Chrome, Edge, Brave), say what
# the User-Agent no longer does: Windows 11 apart from 10 (its platform
# version 13 and up), macOS's version, the device's model, the brand (Brave
# says Chrome in its User-Agent). A browser that hides the rest (Brave on a
# phone may send a desktop's Linux User-Agent) is known by its touch screen.
module VueScaffold::UserAgent
  module_function

  # most specific first: Edge, Opera and Samsung say Chrome too, Chrome says Safari
  BROWSERS = [
    [ %r{EdgA?/(\d+)}, 'Edge' ], [ %r{EdgiOS/(\d+)}, 'Edge' ], [ %r{OPR/(\d+)}, 'Opera' ], [ %r{SamsungBrowser/(\d+)}, 'Samsung Internet' ],
    [ %r{FxiOS/(\d+)}, 'Firefox' ], [ %r{Firefox/(\d+)}, 'Firefox' ], [ %r{CriOS/(\d+)}, 'Chrome' ], [ %r{Chrome/(\d+)}, 'Chrome' ],
    [ %r{Version/(\d+)(?:\.\d+)*.*Safari/}, 'Safari' ]
  ].freeze

  def describe(agent, hints = nil)
    agent = agent.to_s
    browser = BROWSERS.each { |pattern, name| (found = agent.match(pattern)) && (break "#{name} #{found[1]}") }
    browser = nil unless browser.is_a?(String)
    system, kind = system_of(agent)
    browser, system, kind = with_hints(browser, system, kind, hints) if hints.is_a?(Hash) && hints.any?
    label = if browser || system
              I18n.t('audit.texts.device_label', browser: browser || I18n.t('audit.texts.device_unknown_browser'), system: system || I18n.t('audit.texts.device_unknown_system'),
                                                 kind: I18n.t("audit.texts.device_#{kind}"))
            else
              agent.first(60).presence || I18n.t('audit.texts.device_unknown')
            end
    { 'browser' => browser, 'system' => system, 'kind' => kind, 'label' => label }
  end

  BRANDS = { 'Google Chrome' => 'Chrome', 'Microsoft Edge' => 'Edge', 'Brave' => 'Brave', 'Opera' => 'Opera', 'Samsung Internet' => 'Samsung Internet', 'Vivaldi' => 'Vivaldi' }.freeze

  # the User-Agent's guess, bettered by the client hints given
  def with_hints(browser, system, kind, hints)
    hints = hints.to_h.transform_keys(&:to_s)
    text = ->(value) { value.to_s.strip.first(60).presence }
    brands = Array(hints['fullVersionList'].presence || hints['brands']).filter_map { |b| b.respond_to?(:to_h) && [ text.(b.to_h.transform_keys(&:to_s)['brand']), text.(b.to_h.transform_keys(&:to_s)['version']) ] }
    named = brands.find { |name, _| BRANDS.key?(name) && name != 'Google Chrome' } || brands.find { |name, _| BRANDS.key?(name) }
    browser = "#{BRANDS[named[0]]} #{named[1].to_s[/\A\d+/]}".strip if named
    platform = text.(hints['platform'])
    major, minor = hints['platformVersion'].to_s.split('.').map(&:to_i)
    model = text.(hints['model'])
    touch = hints['touch'] == true || hints['touch'].to_s == 'true'
    mobile = hints['mobile'] == true || hints['mobile'].to_s == 'true'
    small = hints['small'] == true || hints['small'].to_s == 'true'
    case platform
    when 'Windows' then system, kind = (major.to_i >= 13 ? 'Windows 11' : major.to_i.positive? ? 'Windows 10' : 'Windows'), 'computer'
    when 'macOS' then system, kind = (major.to_i.positive? ? "macOS #{[ major, minor ].compact.join('.')}" : 'macOS'), 'computer'
    when 'Android' then system, kind = "Android #{major if major.to_i.positive?}".strip, (mobile || small ? 'phone' : 'tablet')
    when 'Chrome OS', 'ChromeOS' then system, kind = 'ChromeOS', 'computer'
    when 'Linux'
      # (a desktop's User-Agent on a touch screen: a phone or tablet asking for desktop pages, Brave hiding its own)
      system, kind = touch && !mobile ? [ 'Android', (small ? 'phone' : 'tablet') ] : [ 'Linux', 'computer' ]
    end
    kind = 'phone' if mobile && kind == 'computer'
    system = [ system, model ].compact.join(' · ') if model && system
    [ browser, system, kind ]
  end

  # [ system and version, kind ]
  def system_of(agent)
    if (found = agent.match(/(?:iPhone|CPU) OS (\d+)(?:_(\d+))?/)) && agent.match?(/iPhone|iPod/)
      [ "iOS #{[ found[1], found[2] ].compact.join('.')}", 'phone' ]
    elsif agent.include?('iPad')
      [ "iPadOS #{agent[/OS (\d+)/, 1]}".strip, 'tablet' ]
    elsif (found = agent.match(/Android (\d+(?:\.\d+)?)/))
      [ "Android #{found[1]}", agent.include?('Mobile') ? 'phone' : 'tablet' ]
    elsif agent.include?('Windows')
      [ 'Windows', 'computer' ] # (Windows 10 and 11 say the same: NT 10.0)
    elsif agent.include?('CrOS')
      [ 'ChromeOS', 'computer' ]
    elsif agent.include?('Mac OS X') || agent.include?('Macintosh')
      [ 'macOS', 'computer' ] # (its version frozen in the User-Agent: never told)
    elsif agent.include?('Linux')
      [ 'Linux', 'computer' ]
    else
      [ nil, 'computer' ]
    end
  end
end
