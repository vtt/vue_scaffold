# Menus declared by the models, kept in the Menu table at boot.
#
#   def self.vs_config
#     { menu: { name: 'email.domains', parent: 'email', label: 'Domains', icon: 'fa-sitemap', order: 100 }, ... }
#   end
#
# `menu` is one entry or a list. An entry has a unique `name` (default: the
# model path with dots, "email.domains"), an optional `parent` (another
# menu's name, declared by a model or created by hand), an optional `action`
# (a collection action: link "Translation#download"; default the model's
# list), an optional `search` (the list opened already searched, as
# d.scaffold's: { column => value } or { column => { operator:, value1:,
# value2: } }, search columns of the model's list; VueScaffold::ListSearch:
# kept in the link, 'WireguardConfig?mine=yes') and Menu attributes (label,
# i18n, icon, order, display, history, role, link_confirm, link_method,
# enabled). A declared menu opens a model: it shows as the model allows
# (VueScaffold::Visibility). Two entries may open one model, one of them
# searched ('devices' and 'devices.mine'): each its own URL, the search in it.
#
# At boot (sync!), for every declared menu:
# - missing from the table (never created, or deleted): created as declared
# - present: its parent and its link to the model (its search with it) are
#   restored if they changed; everything else (label, order, icon, ...)
#   stays as edited
# - its parent missing (neither declared nor in the table): placed at the top
#   level with a warning in the log, and moved under the parent at the next
#   boot once it exists
# Menus created by hand are left alone.
module VueScaffold::Menus
  ATTRIBUTES = %i[label i18n icon order display history role link_confirm link_method enabled].freeze

  Definition = Struct.new(:model, :name, :parent, :link, :attributes, keyword_init: true)

  module_function

  # Runs sync! when the application boots, except in rake tasks (migrations,
  # seeds: seeds call sync! themselves), in tests, or when turned off
  # (VueScaffold.config.sync_menus = false).
  def sync_at_boot
    return unless VueScaffold.config.sync_menus
    return if Rails.env.test? || (defined?(Rake.application) && Rake.application.top_level_tasks.any?)
    sync!
  rescue ActiveRecord::NoDatabaseError
    nil # no database yet (bin/rails db:create, a new app): nothing to sync
  rescue ActiveRecord::ActiveRecordError, PG::Error => e
    Rails.logger.warn("vue_scaffold: menus not synchronized (#{e.class}: #{e.message})")
  end

  # Creates missing declared menus and restores the parent and link of the
  # others. Returns the names of the menus it created or changed.
  def sync!
    # before the app has its Menu class (vue_scaffold:install not run yet) or its table (not migrated)
    return [] unless 'VueScaffold::Menu'.safe_constantize&.table_exists?
    changed = []
    ordered(definitions).each do |definition|
      parent_id = definition.parent && VueScaffold::Menu.unscoped.where(name: definition.parent).pick(:id)
      # a parent neither declared nor created (yet): top level for now, so the
      # menu shows; it moves under the parent on the boot after it exists
      if definition.parent && parent_id.nil?
        Rails.logger.warn("vue_scaffold: menu #{definition.name}: parent #{definition.parent} does not exist, placed at the top level")
      end
      menu = VueScaffold::Menu.unscoped.find_by(name: definition.name)
      if menu.nil?
        VueScaffold::Menu.create!(definition.attributes.merge(name: definition.name, link: definition.link, parent_id: parent_id))
        changed << definition.name
      else
        updates = {}
        updates[:parent_id] = parent_id if menu.parent_id != parent_id
        declared = VueScaffold::Menu.new(link: definition.link)
        updates[:link] = definition.link if menu.target != declared.target || menu.search_columns != declared.search_columns
        # a translation key declared since: filled in (one someone set stays)
        updates[:i18n] = definition.attributes[:i18n] if menu.i18n.blank? && definition.attributes[:i18n].present?
        next if updates.empty?
        menu.update!(updates)
        changed << definition.name
      end
    rescue ActiveRecord::RecordNotUnique
      next # created meanwhile by another process booting
    rescue ActiveRecord::RecordInvalid => e # (a link that is neither a model, a path nor a web address)
      Rails.logger.warn("vue_scaffold: menu #{definition.name} not synchronized (#{e.message})")
      next
    end
    changed
  end

  # Every declared menu, once: a name declared by several models (a shared
  # parent each declares) is the first one's, with a warning. Each restoring
  # its own link would rewrite the menu once per model at every boot, each an
  # audited update (and, with replication on, a change sent to every node).
  def definitions
    all = VueScaffold::Paths.registry.values.flat_map do |model|
      config = model.vs_config
      entries = config.is_a?(Hash) ? (config[:menu] || config['menu']) : nil
      Array.wrap(entries).map { |entry| definition(model, entry) }
    end
    all.group_by(&:name).map do |name, same|
      if same.map(&:link).uniq.size > 1
        Rails.logger.warn("vue_scaffold: menu #{name} declared by #{same.map { |d| d.model.name }.join(', ')}: #{same.first.model.name}'s kept")
      end
      same.first
    end
  end

  def definition(model, entry)
    entry = entry.to_h.symbolize_keys
    action = entry[:action].presence
    name = (entry[:name] || model.vs_path.tr('/', '.')).to_s
    search = begin
      VueScaffold::ListSearch.columns(entry[:search])
    rescue ArgumentError => e # (the entry kept, opening the list as it is)
      Rails.logger.warn("vue_scaffold: menu #{name}: search left out (#{e.message})")
      nil
    end
    Rails.logger.warn("vue_scaffold: menu #{name}: search left out (an action's link, not a list)") if search && action
    link = if action then "#{model.name}##{action}"
           elsif search then "#{model.name}?#{link_query(search)}"
           else model.name
           end
    Definition.new(model: model, name: name, parent: entry[:parent]&.to_s, link: link, attributes: entry.slice(*ATTRIBUTES))
  end

  # a search as a link's query: column=value for equal, else the advanced
  # search's keys (budget[operator]=gt&budget[value1]=5)
  def link_query(columns)
    Rack::Utils.build_nested_query(columns.transform_values { |c| c.keys == %w[operator value1] && c['operator'] == 'eq' ? c['value1'] : c })
  end

  # parents before their children
  def ordered(definitions)
    pending = definitions.dup
    names = pending.map(&:name)
    result = []
    until pending.empty?
      ready = pending.select { |d| d.parent.nil? || !names.include?(d.parent) || result.any? { |r| r.name == d.parent } }
      ready = [ pending.first ] if ready.empty? # a cycle: keep going
      result.concat(ready)
      pending -= ready
    end
    result
  end
end
