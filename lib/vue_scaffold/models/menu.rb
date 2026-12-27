# Platform model: the behaviour of VueScaffold::Menu
# (app/models/vue_scaffold/menu.rb includes it).
module VueScaffold::Models::Menu
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing, :commenting

    belongs_to :parent, class_name: 'VueScaffold::Menu', required: false, inverse_of: :children

    has_many :children, class_name: 'VueScaffold::Menu', foreign_key: 'parent_id', inverse_of: :parent, dependent: :destroy

    validates :name, presence: true, uniqueness: true
    # a link opens the app's pages or a web address, never a script (javascript:, data:)
    validate { errors.add(:link, :invalid) if will_save_change_to_link? && !link_safe? } # (links stored before the rule: kept, not sent)

    after_initialize :set_default_order

    default_scope { order("menus.order asc, menus.label") }

  end

  class_methods do
    def generate(user, menus, parent_id = nil)
      items = []
      visible = false
      children = menus.select {|m| m.parent_id == parent_id}
      if children.count > 0
        children.sort {|x,y| x.order <=> y.order}.each do |menu|
          next unless menu.enabled
          enabled = menu.accessible?(user)
          nested = generate(user, menus, menu.id)
          label = menu.label
          if menu.i18n.to_s.length > 0
            i18n_key, count = menu.i18n.split(',')
            count = count.to_i rescue 0
            i18n_options = { default: menu.label }
            i18n_options[:count] = count if count > 0
            label = I18n.t(i18n_key, **i18n_options) rescue menu.label # (options as keywords: a positional hash raises, and every label stayed in English)
          end
          item = { label: label, enabled: enabled, nohistory: !menu.history, display: menu.display, icon: menu.icon, url: menu.url }
          item[:items] = nested[0] if nested[1]
          if enabled || nested[1]
            items << item
            visible = true
          end
        end
      end
      [ items, visible ]
    end

    # Lists show top-level entries (those the person may read: VueScaffold::Model.vs_tree_roots)
    # unless nested, searching or refreshing one row.
    def vs_list_scope(nesting:, params:, user: nil) = vs_tree_roots(nesting: nesting, params: params, user: user)

    def vs_config
      {
        menu: { name: 'maintenance.system.menus', parent: 'maintenance.system', i18n: 'activerecord.models.menu,2', label: 'Menus', icon: 'fa-map-signs', order: 300 },
        create: {
          columns: [ :parent, :name, :order, :i18n, :label, :link, :link_confirm, :link_method, :icon, :display, :access, :role, :enabled, :history ]
        },
        update: {
          columns: [ :parent, :name, :order, :i18n, :label, :link, :link_confirm, :link_method, :icon, :display, :access, :role, :enabled, :history ]
        },
        list: {
          columns: [ :name, :order, :enabled, :children, :label, :icon, :display, :access, :role, :history ]
        },
        show: {
          columns: [ :id, :parent, :name, :order, :enabled, :children, :i18n, :label, :link, :link_confirm, :link_method, :icon, :display, :access, :role, :history ]
        },
        columns: {
          access: { css_class: 'vs-center', form_ui: :select, options: { select: VueScaffold::Visibility::LEVELS }, search_ui: :select, description: :'menu.descriptions.access' },
          children: { show_nested_column: true },
          display: { css_class: 'vs-center', form_ui: :select, options: { select: VueScaffold::Menu::DISPLAYS }, search_ui: :select },
          icon: { css_class: 'vs-tight' },
          link: { description: :'menu.descriptions.link' },
          name: { css_class: 'vs-tight' },
          order: { css_class: 'vs-center' },
          role: { css_class: 'vs-center', form_ui: :select, options: { select: VueScaffold::Membership::ROLES }, search_ui: :select }
        },
        sorting: { order: :asc }
      }
    end
  end

  ACCESS = VueScaffold::Visibility::LEVELS

  DISPLAYS = { 0 => :'menu.display.internal', 2 => :'menu.display.external' } # 1 was a popup, never built

  # What the link opens, as [model, collection action or nil], or nil for a
  # literal URL. A link names
  #   'Email::Domain'               the model's scaffold (its list)
  #   'WireguardConfig?mine=yes'    its list, opened searched (search_columns):
  #                                 column=value (equal), or the advanced
  #                                 search's operators,
  #                                 budget[operator]=gt&budget[value1]=5
  #   'Configuration#clear_cache'   a collection action of the model
  #   'vue_scaffold_root_path'     the gem's dashboard, under the mount path
  #                                 (config.mount_path: '/admin', '/de/admin')
  #   '/', '/en/page', 'https://..' a literal URL (the app's own pages)
  # Route helper names used before ('email_domains_path',
  # 'clear_cache_configurations_path') are still understood.
  def target
    link = self.link.to_s.strip
    return if link.empty? || link.start_with?('/') || link.include?('://')
    if link.end_with?('_path')
      name = link.delete_suffix('_path')
      VueScaffold::Paths.registry.each_value do |model|
        key = model.model_name.route_key
        return [ model, nil ] if name == key
        return [ model, name.delete_suffix("_#{key}") ] if name.end_with?("_#{key}")
      end
      return
    end
    model_name, action = link.split('?', 2).first.split('#', 2)
    model = model_name.safe_constantize
    [ model, action.presence ] if model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded?
  end

  # The search a model's link carries (after ?), as the advanced search's
  # columns ({ column => { 'operator', 'value1', ... } }, VueScaffold::ListSearch),
  # or nil: none, or not a model's list. ArgumentError (strict: true) for one
  # that isn't a search.
  def search_columns(strict: false)
    model_name, query = link.to_s.strip.split('?', 2)
    return nil if query.blank? || model_name.include?('/') || model_name.include?('#')
    VueScaffold::ListSearch.columns(Rack::Utils.parse_nested_query(query))
  rescue ArgumentError, Rack::Utils::ParameterTypeError, Rack::Utils::InvalidParameterError
    raise if strict
    nil
  end

  # Whether the entry shows (VueScaffold::Visibility; a convenience, never a
  # guard). A model's screen or action: as the model allows it (list, or the
  # action's own rule), or by grants on the entry; its access level plays no
  # part. Another link: by its access level, or by grants on the entry.
  # A role counts among the groups that give the read.
  def accessible?(user)
    viewer = VueScaffold::Visibility.viewer(user)
    return false unless viewer
    return true if viewer.admin?
    return true if VueScaffold::Visibility.granted?(viewer, self, role)
    model, action = target
    return VueScaffold::Visibility.open_to?(viewer, access, role) unless model
    VueScaffold::Visibility.may_open?(viewer, model, action, role)
  end

  ROOT_LINK = 'vue_scaffold_root_path'.freeze
  # a path of this site, or a web address: never /\host or //host (browsers
  # read them as another site), no spaces, backslashes or control characters
  WEB_LINK = %r{\A(?:/(?![/\\])|https?://)[^\s\\[:cntrl:]]*\z}i

  # A model, an action, the dashboard, a path or a web address: nothing else
  # (a javascript: link would run as whoever clicks it).
  def link_safe?
    link = self.link.to_s.strip
    return true if link.empty? || link == ROOT_LINK || link.match?(WEB_LINK)
    return false if target.nil?
    model_link_search_ok?
  end

  # a model's link with a search (?): a list, not an action, and a search
  def model_link_search_ok?
    model_name, query = link.to_s.strip.split('?', 2)
    return true if query.nil?
    return false if model_name.include?('#') || query.strip.empty?
    search_columns(strict: true).present?
  rescue ArgumentError, Rack::Utils::ParameterTypeError, Rack::Utils::InvalidParameterError
    false
  end

  # A model's list searched (its link's ?...) opens at its own URL, the
  # search in it as the client sends it (_searching_): the list opens
  # searched, the person can reset it, and an entry for the same list
  # unsearched is another page (its own window, history, reload).
  def url
    locale = (I18n.locale == I18n.default_locale ? nil : I18n.locale)
    return VueScaffold::Paths.root(locale: locale) if self.link.to_s.strip == ROOT_LINK
    model, action = target
    return (link_safe? ? self.link.to_s.strip : nil) unless model # (stored before the rule: not sent)
    path = model.vs_collection_path(action, locale: locale)
    columns = (search_columns unless action)
    columns ? "#{path}?_searching_=#{ERB::Util.url_encode({ 'columns' => columns }.to_json)}" : path
  end

  def to_label
    self.label
  end

  private

  def set_default_order
    unless self.persisted?
      max_order = (self.parent_id ? self.parent.children.maximum(:order) : VueScaffold::Menu.where(parent_id: nil).maximum(:order))
      self.order ||= (max_order ? (max_order/100 + 1) * 100 : 0);
    end
  end
end
