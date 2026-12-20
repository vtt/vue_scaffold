# Platform model: the behaviour of VueScaffold::Help
# (app/models/vue_scaffold/help.rb includes it).
module VueScaffold::Models::Help
  extend ActiveSupport::Concern
  include VueScaffold::AdminTable
  include VueScaffold::Model
  include VueScaffold::Authorizable
  include VueScaffold::Serializable

  included do
    scaffold :private, :auditing

    belongs_to :parent, class_name: 'VueScaffold::Help', required: false, inverse_of: :children

    has_many :children, class_name: 'VueScaffold::Help', foreign_key: 'parent_id', inverse_of: :parent, dependent: :destroy
    has_many :translations, class_name: 'VueScaffold::HelpTranslation', inverse_of: :help, dependent: :destroy # (its other languages)

    validates :name, presence: true, uniqueness: true

  end

  class_methods do
    def generate(user, helps, parent_id = nil)
      items = []
      children = helps.select {|m| m.parent_id == parent_id}
      if children.count > 0
        children.sort {|x,y| x.order <=> y.order}.each do |help|
          next unless help.accessible?(user)
          item = { title: help.local_title, icon: help.icon, id: help.id, name: help.name }
          nested = generate(user, helps, help.id)
          next if nested.empty? && help.data.to_h['hide_empty'] # (a section none of whose pages the user sees: not listed)
          item[:items] = nested if nested.count > 0
          items << item
        end
      end
      items
    end

    # Lists show top-level entries (those the person may read: VueScaffold::Model.vs_tree_roots)
    # unless nested, searching or refreshing one row.
    def vs_list_scope(nesting:, params:, user: nil) = vs_tree_roots(nesting: nesting, params: params, user: user)

    def vs_config
      {
        menu: { name: 'maintenance.system.helps', parent: 'maintenance.system', i18n: 'activerecord.models.help,2', label: 'Helps', icon: 'fa-question-circle', order: 200 },
        actions: { fetch: { menu: false } }, # (the Help pane's pages)
        create: {
          columns: [ :parent, :access, :role, :target, :order, :name, :icon, :title, :content ]
        },
        list: {
          columns: [ :name, :title, :icon, :children, :translations, :order, :access, :role ],
          permissions: false
        },
        show: {
          columns: [ :id, :parent, :name, :title, :icon, :children, :translations, :order, :access, :role, :target ]
        },
        columns: {
          access: { css_class: 'vs-center', form_ui: :select, options: { select: VueScaffold::Visibility::LEVELS }, search_ui: :select, description: :'menu.descriptions.help_access' },
          role: {
            css_class: 'vs-center',
            form_ui: :select,
            options: {
              select: VueScaffold::Membership::ROLES
            },
            search_ui: :select
          },
          name: { css_class: 'vs-tight' },
          target: { description: :'menu.descriptions.help_target' }, # (a screen: the page shows to who may open it)
          order: { css_class: 'vs-center' },
          content: { css_class: 'vs-wrap', form_ui: :editor },
          children: { show_nested_column: true },
          translations: { show_nested_column: true } # (its other languages: each edited there)
        },
        sorting: { order: :asc }
      }
    end

    # the help permission (site-wide)
    def fetch_authorized_for?(user, record = nil, options = {})
      !!VueScaffold.principal(user).try(:site_permission?, 'help') # (visitors: when granted to the Anonymous group)
    end
  end

  # Shown to users whose highest group role (User#role) is at least the
  # help's role; site admins see every help.
  # how a help page is named in lists, selects and messages
  def to_label = title.presence || name

  # its title and content in the language asked (its translations), else
  # its own (English)
  def local_title(locale = I18n.locale) = translation_in(locale)&.title.presence || title
  def local_content(locale = I18n.locale) = translation_in(locale)&.content.presence || content

  # its translation into a language (the loaded ones when they are: a list's)
  def translation_in(locale)
    code = locale.to_s
    return nil if code == VueScaffold::Helps::DEFAULT_LOCALE
    translations.loaded? ? translations.find { |t| t.code == code } : translations.find_by(code: code)
  end

  # the screen it is about (target: a scaffolded model's name, "Model#action"
  # for another action): [model, action], or nil
  def target_model
    model_name, action = target.to_s.strip.split('#', 2)
    return if model_name.blank?
    model = model_name.safe_constantize
    [ model, action.presence ] if model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded?
  end

  # Whether the page shows (VueScaffold::Visibility): by its access level,
  # or by grants on it; a role counts among the groups that give the read.
  # (Help itself needs the site-wide help permission.)
  def accessible?(user)
    viewer = VueScaffold::Visibility.viewer(user)
    return false unless viewer
    return true if viewer.admin?
    return true if VueScaffold::Visibility.granted?(viewer, self, role)
    model, action = target_model
    return false if target.present? && !model # (a screen the app doesn't have: nobody but admins)
    return VueScaffold::Visibility.open_to?(viewer, access, role) unless model
    VueScaffold::Visibility.may_open?(viewer, model, action, role) # (about a screen: who may open it, as its menu)
  end

  # its parents' ids, nearest first (a cycle in the data stops at the repeat)
  def ancestor_ids
    ids = []
    node = self
    while (node = node.parent) && !ids.include?(node.id) && node.id != id
      ids << node.id
    end
    ids
  end

  # its title and its parents', nearest first (a cycle stops at the repeat)
  def titles
    nodes = [ self ]
    while (node = nodes.last.parent) && !nodes.include?(node)
      nodes << node
    end
    nodes.map(&:local_title)
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    def action_fetch
      @help = {}
      if params['id'] == '0' && params['name'].blank?
        helps = VueScaffold::Help.unscoped.where.not(name: 'home')
        if params['query'].to_s.length > 0 # (in the language shown, and its own)
          pattern = "%#{VueScaffold::Help.sanitize_sql_like(params['query'].to_s)}%"
          translated = VueScaffold::HelpTranslation.unscoped.where(code: I18n.locale.to_s).where('title ILIKE :q OR content ILIKE :q', q: pattern).select(:help_id)
          found = helps.where('content ILIKE :q OR title ILIKE :q', q: pattern).or(helps.where(id: translated)).to_a
          # the pages found, with the sections leading to them (the list is a tree from the top)
          ids = found.flat_map { |h| [ h.id, *h.ancestor_ids ] }.uniq
          helps = helps.where(id: ids)
        end
        help = VueScaffold::Help.find_by(name: 'home')
        help = nil unless help&.accessible?(@user) # (its access level and role, like every page)
        @help[:title] = help&.local_title.to_s
        @help[:content] = help&.local_content.to_s
        pages = helps.select(:id, :parent_id, :name, :icon, :order, :title, :access, :role, :target, :data).to_a
        ActiveRecord::Associations::Preloader.new(records: pages, associations: :translations, # (their titles in the language shown)
                                                  scope: VueScaffold::HelpTranslation.unscoped.where(code: I18n.locale.to_s)).call
        @help[:items] = VueScaffold::Help.generate(@user, pages)
        respond(@help, :ok)
      else
        # by id, or by name (a page's link to another: #help:<name>)
        help = params['name'].present? ? VueScaffold::Help.find_by(name: params['name'].to_s) : VueScaffold::Help.find_by(id: params['id'])
        return halt(:not_found) unless help
        return halt(refusal_status) unless ([ help ] + VueScaffold::Help.unscoped.where(id: help.ancestor_ids).to_a).all? { |h| h.accessible?(@user) }
        respond({ title: help.titles.reverse.join(' » '), content: help.local_content.to_s, id: help.id, pids: { help.id => true }.merge(help.ancestor_ids.map {|x| [x, false]}.to_h) }, :ok)
      end
    end
  end
end
