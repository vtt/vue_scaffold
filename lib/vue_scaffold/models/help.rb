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

    validates :name, presence: true, uniqueness: true

  end

  class_methods do
    def generate(user, helps, parent_id = nil)
      items = []
      children = helps.select {|m| m.parent_id == parent_id}
      if children.count > 0
        children.sort {|x,y| x.order <=> y.order}.each do |help|
          next unless help.accessible?(user)
          item = { title: help.title, icon: help.icon, id: help.id }
          nested = generate(user, helps, help.id)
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
          columns: [ :parent, :access, :role, :order, :name, :icon, :title, :content ]
        },
        list: {
          columns: [ :name, :title, :icon, :children, :order, :access, :role ],
          permissions: false
        },
        show: {
          columns: [ :id, :parent, :name, :title, :icon, :children, :order, :access, :role ]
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
          order: { css_class: 'vs-center' },
          content: { css_class: 'vs-wrap', form_ui: :editor },
          children: { show_nested_column: true }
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

  # Whether the page shows (VueScaffold::Visibility): by its access level,
  # or by grants on it; a role counts among the groups that give the read.
  # (Help itself needs the site-wide help permission.)
  def accessible?(user)
    viewer = VueScaffold::Visibility.viewer(user)
    return false unless viewer
    return true if viewer.admin?
    VueScaffold::Visibility.open_to?(viewer, access, role) || VueScaffold::Visibility.granted?(viewer, self, role)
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
    nodes.map(&:title)
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    def action_fetch
      @help = {}
      if params['id'] == '0'
        helps = VueScaffold::Help.unscoped.where.not(name: 'home')
        helps = helps.where("content ILIKE ?", "%#{params['query'].to_s}%") if params['query'].to_s.length > 0
        help = VueScaffold::Help.find_by(name: 'home')
        help = nil unless help&.accessible?(@user) # (its access level and role, like every page)
        @help[:title] = help&.title.to_s
        @help[:content] = help&.content.to_s
        @help[:items] = VueScaffold::Help.generate(@user, helps.select(:id, :parent_id, :icon, :order, :title, :access, :role))
        respond(@help, :ok)
      else
        help = VueScaffold::Help.find_by(id: params['id'])
        return halt(:not_found) unless help
        return halt(refusal_status) unless ([ help ] + VueScaffold::Help.unscoped.where(id: help.ancestor_ids).to_a).all? { |h| h.accessible?(@user) }
        respond({ title: help.titles.reverse.join(' » '), content: help.content.to_s, id: help.id, pids: { help.id => true }.merge(help.ancestor_ids.map {|x| [x, false]}.to_h) }, :ok)
      end
    end
  end
end
