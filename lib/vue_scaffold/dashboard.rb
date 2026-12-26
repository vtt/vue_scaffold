# The dashboard at the root path, declared by the host app:
#
#   VueScaffold.configure do |config|
#     config.dashboard do |d|
#       d.values 'Version', area: :left, admin: true do |user|      # label => value
#         { 'Branch' => '...', 'Commit' => '...' }
#       end
#       d.table 'Database', area: :right, columns: %w[Table Size] do |user| # (every other row shaded, as the lists: striped: false for none; align: { 'Size' => :right })
#         [ [ 'users', '1 MB' ], ... ]                                 # rows (none: empty:, else "Nothing")
#       end
#       d.text('Mail queue', area: :main, refresh: 60) { |user| `mailq` } # preformatted
#       d.html('Notice', area: :main) { |user| '<b>...</b>' }           # trusted HTML
#       d.frame 'Report', url: '/report.html', area: :main               # embedded page
#       d.scaffold 'Recent activity', model: 'Audit', area: :main        # a model's list
#       d.scaffold 'To moderate', model: 'Post', search: { status: 4 }   # ...searched first
#       d.component('Weather', 'my-weather', area: :main) { |user| {...} } # the app's Vue component
#       d.replication; d.failed_jobs; d.sign_ins; d.database; d.top_queries # ready-made (dashboard/built_in.rb)
#     end
#   end
#
# Options for every widget: area (:left, :main or :right; :side means :left;
# the side panels appear only when they hold a widget), order, refresh (seconds),
# admin: true (admins only), if: ->(user) { ... } (who sees it), max_height
# (a widget's greatest height, in any column, never a fixed one: a CSS length,
# '50%' of its column's height, '200px', 'none'; '25%' by default on
# desktops; one alone in its column fills it regardless). A block
# receives the user (nil for a visitor, when the Anonymous group holds the
# dashboard permission) and returns the widget's data; it runs only for users
# who see the widget, and a failing block shows an error in its widget only.
# A scaffold widget is shown to users who may list its model, the rows they
# may see. Its search: the list searched as it opens (the viewer can clear
# it): { column => value } (equal), or { column => { operator:, value1:,
# value2: } } (the advanced search's operators), each a search column of the
# model's list; or ->(user) { that hash }, for the one viewing (their id).
class VueScaffold::Dashboard
  TYPES = %i[values table text html frame scaffold component].freeze
  AREAS = %i[left main right].freeze
  ALIGN = %w[left center right].freeze # (a table's columns: align: { 'Size' => :right })
  MAX_HEIGHT = /\A(none|\d+(\.\d+)?(px|%|em|rem|vh))\z/ # (a main widget's most: a CSS length, never any other CSS)

  Widget = Struct.new(:id, :type, :title, :area, :order, :refresh, :visibility, :data, :options, keyword_init: true)

  attr_reader :widgets

  def initialize
    @widgets = []
  end

  def values(title, **options, &block) = add(:values, title, options, block)
  # (striped unless it says striped: false: every other row shaded, as the lists)
  def table(title, columns:, **options, &block) = add(:table, title, { striped: true }.merge(options).merge(columns: columns), block)
  def text(title, **options, &block) = add(:text, title, options, block)
  def html(title, **options, &block) = add(:html, title, options, block)
  def frame(title, url:, **options) = add(:frame, title, options.merge(url: url), nil)
  def scaffold(title, model:, **options) = add(:scaffold, title, options.merge(model: model.to_s), nil)
  def component(title, name, **options, &block) = add(:component, title, options.merge(component: name.to_s), block)

  # The widgets `user` sees, with their data (only `id`: that one, to refresh it).
  def payload(user, id: nil)
    widgets.select { |w| (id.nil? || w.id == id) && visible?(w, user) }.sort_by { |w| [ AREAS.index(w.area), w.order ] }.map do |w|
      { id: w.id, type: w.type, title: w.title, area: w.area, refresh: w.refresh }.merge(w.options).merge(content(w, user))
    end
  end

  private

  def add(type, title, options, block)
    options = options.dup
    admin = options.delete(:admin)
    condition = options.delete(:if)
    id = (options.delete(:id) || title.to_s.parameterize(separator: '_')).to_s
    raise ArgumentError, "dashboard widget #{id} declared twice" if @widgets.any? { |w| w.id == id }
    area = (options.delete(:area) || :main).to_sym
    area = :left if area == :side
    raise ArgumentError, "dashboard widget #{id}: area must be one of #{AREAS.join(', ')}" unless AREAS.include?(area)
    max_height = options[:max_height]
    raise ArgumentError, "dashboard widget #{id}: max_height must be a CSS length ('50%', '200px', '20em', '40vh') or 'none'" unless max_height.nil? || MAX_HEIGHT.match?(max_height.to_s)
    options[:max_height] = max_height.to_s if max_height
    if (align = options[:align])
      valid = align.is_a?(Hash) && align.values.all? { |a| ALIGN.include?(a.to_s) }
      raise ArgumentError, "dashboard widget #{id}: align must be { column => #{ALIGN.join(' | ')} }" unless valid
      options[:align] = align.to_h { |column, a| [ column.to_s, a.to_s ] }
    end
    @widgets << Widget.new(id: id, type: type, title: title.to_s, area: area,
                           order: options.delete(:order) || @widgets.size, refresh: options.delete(:refresh),
                           visibility: { admin: admin, if: condition }, data: block, options: options)
    self
  end

  def visible?(widget, user)
    return false if widget.visibility[:admin] && !user.try(:admin?)
    return false if widget.visibility[:if] && !condition_met?(widget, user)
    if widget.type == :scaffold
      model = widget.options[:model].safe_constantize
      return false unless model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded?
      return false if model.respond_to?(:list_authorized_for?) && !model.list_authorized_for?(user)
    end
    true
  end

  # an if: lambda that raises (written for signed-in users, given a visitor's
  # nil): the widget is not shown, the others still are
  def condition_met?(widget, user)
    widget.visibility[:if].call(user)
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { dashboard_widget: widget.id })
    false
  end

  def content(widget, user)
    case widget.type
    when :scaffold
      search = widget.options[:search]
      search = search.call(user) if search.respond_to?(:call) # (->(user) { ... }: searched for the one viewing)
      search = search.presence
      search &&= { columns: search.to_h { |column, value| [ column.to_s, value.is_a?(Hash) ? value.transform_keys(&:to_s) : { 'operator' => 'eq', 'value1' => value.to_s } ] } }
      { url: widget.options[:model].constantize.vs_collection_path, search: search }
    when :frame
      {}
    else
      { data: widget.data&.call(user) }
    end
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { dashboard_widget: widget.id })
    { error: user.try(:admin?) ? "#{e.class}: #{e.message}".truncate(300) : e.class.name } # (the message, SQL included: site admins only)
  end
end

require_relative 'dashboard/built_in' # (d.replication, d.failed_jobs, d.sign_ins, d.database)
