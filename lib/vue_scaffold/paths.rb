# Addresses of scaffold screens and commands, by model instead of Rails
# routes. Each scaffolded model has a path (Model.vs_path, by default
# model_name.collection: Email::Domain -> "email/domains", Group -> "groups"),
# and commands follow the resources convention below it:
#
#   GET    /email/domains             index        POST /email/domains   create
#   GET    /email/domains/new         new
#   GET    /email/domains/:id         show         PUT|PATCH  .../:id    update   (:id a UUID or number)
#   GET    /email/domains/:id/edit    edit         DELETE     .../:id    destroy
#   any    /email/domains/:id/:action member action (recycle_show, add_user, ...)
#   any    /email/domains/:action     collection action (recycle_list, ...)
#
# below an optional locale and the mount path (config.mount_path, '/admin'
# by default): "/en/admin/email/domains". The mount path itself (or
# "/en/admin") is the root (the dashboard, Session#root). The socket
# dispatcher resolves commands with it, and one catch-all route serves the
# page shell for these URLs. Paths outside the mount path aren't the gem's.
module VueScaffold::Paths
  # actions every scaffold has; which need a record and which must not
  MEMBER_ACTIONS = %w[show edit update destroy recycle_show recycle_recover recycle_expunge attachment].freeze
  COLLECTION_ACTIONS = %w[index new create preferences recycle_list recycle_expunge_all download_csv upload_csv].freeze
  RECYCLING_ACTIONS = %w[recycle_list recycle_show recycle_recover recycle_expunge recycle_expunge_all].freeze

  Target = Struct.new(:model, :action, :id, :locale, keyword_init: true)

  module_function

  def collection(model, action = nil, locale: I18n.locale)
    "#{prefix(locale)}/#{model.vs_path}#{"/#{action}" if action}"
  end

  def member(model, id, action = nil, locale: I18n.locale)
    "#{prefix(locale)}/#{model.vs_path}/#{id}#{"/#{action}" if action}"
  end

  def root(locale: I18n.locale) = prefix(locale).presence || '/'

  def prefix(locale) = "#{"/#{locale}" if locale.present?}#{mount}"

  def mount = VueScaffold.config.mount_path

  # The Target a request addresses, or nil (no such screen or action).
  def resolve(path, verb = 'GET')
    segments = path.to_s.split('?').first.to_s.split('/').reject(&:empty?)
    locale = segments.shift if segments.first && locale?(segments.first)
    mounted = mount.split('/').reject(&:empty?)
    return unless segments.first(mounted.size) == mounted
    segments = segments.drop(mounted.size)
    verb = verb.to_s.upcase
    return root_target(locale) if segments.empty?
    model, rest = model_at(segments)
    return unless model
    action, id = case rest.size
                 when 0 then [ { 'GET' => 'index', 'POST' => 'create' }[verb], nil ]
                 when 1
                   if rest[0] == 'new' && verb == 'GET' then [ 'new', nil ]
                   elsif !id?(rest[0]) && actions(model).include?(rest[0]) then [ rest[0], nil ]
                   elsif id?(rest[0]) then [ { 'GET' => 'show', 'PUT' => 'update', 'PATCH' => 'update', 'DELETE' => 'destroy' }[verb], rest[0] ]
                   end
                 when 2 then [ (rest[1] == 'edit' && verb == 'GET' ? 'edit' : rest[1]), rest[0] ]
                 end
    return unless action && actions(model).include?(action)
    return if action == 'preferences' && verb != 'PUT'
    return if id.nil? && member_action?(model, action)
    return if id && COLLECTION_ACTIONS.include?(action)
    Target.new(model: model, action: action, id: id, locale: locale)
  end

  # Whether a URL is a scaffold screen (the page shell serves it).
  def shell?(path)
    target = resolve(path, 'GET')
    target.present? && !target.model.vs_http_only?(target.action, target.id)
  end

  # Actions the model's scaffold has: CRUD, preferences (the person's hidden
  # columns, see Handler::Preferences), the recycle bin with :auditing,
  # and the model's own (ScaffoldActions#action_<name>) that it declares: in
  # vs_config actions: (menu: false for one without a menu entry) or
  # vs_http_actions / vs_download_actions. A method nobody declared is not
  # an action.
  def actions(model)
    VueScaffold.request_cache('scaffold_actions', model.name) do
      declared = (model.vs_normalized_config['actions'] || {}).keys
      builtin_actions(model) + model.vs_http_actions + model.vs_download_actions + (custom_actions(model) & declared) # (an HTTP-only action may be the controller's: no method here)
    end
  end

  # The scaffold's own actions (not the model's): CRUD, preferences, export
  # and import, files, the recycle bin.
  def builtin_actions(model)
    list = %w[index show new create edit update destroy preferences] + model.vs_builtin_http_actions
    model.vs_features.include?(:auditing) ? list + RECYCLING_ACTIONS : list
  end

  # The model's own action methods (ScaffoldActions#action_<name>, its own
  # or from a module it includes: an action models share), declared or not.
  def custom_actions(model)
    VueScaffold::Handler.model_modules(model, :ScaffoldActions)
                        .flat_map { |m| m.instance_methods + m.private_instance_methods } # (a module's: its own and its included modules')
                        .filter_map { |m| m.to_s.delete_prefix('action_') if m.to_s.start_with?('action_') } - builtin_actions(model)
  end

  # A model's own action (ScaffoldActions, or an HTTP-only / download action
  # its app's controller serves) that names no rule (no permission:, no
  # <name>_authorized_for?): site admins only.
  def ruleless_action?(model, action)
    action = action.to_s
    own = custom_actions(model) | (model.vs_http_actions + model.vs_download_actions - builtin_actions(model))
    own.include?(action) && !model.respond_to?("#{action}_authorized_for?", true)
  end

  # Actions declared in the model's config as acting on a record.
  def member_action?(model, action)
    return true if MEMBER_ACTIONS.include?(action)
    declared = (model.vs_normalized_config['actions'] || {})[action]
    declared.is_a?(Hash) && (%w[member batch].include?(declared['type'].to_s) || declared['member'])
  end

  def root_target(locale)
    model = VueScaffold::Session if defined?(VueScaffold::Session)
    Target.new(model: model, action: 'root', id: nil, locale: locale) if model && actions(model).include?('root')
  end

  # The scaffolded model whose path starts the segments (longest match), and
  # the segments after it.
  def model_at(segments)
    [ segments.size, 3 ].min.downto(1) do |n|
      model = registry[segments.first(n).join('/')]
      return [ model, segments.drop(n) ] if model
    end
    nil
  end

  def locale?(segment) = I18n.available_locales.map(&:to_s).include?(segment)

  def id?(segment) = segment.match?(/\A(\d+|\h{8}-\h{4}-\h{4}-\h{4}-\h{12})\z/i)

  # path => model for every scaffolded model (loads the application's models
  # once, so it also finds paths overridden with vs_path). Loaded here even
  # with config.eager_load on: production checks the configs through this in
  # to_prepare, before Rails' own eager loading, and a registry built then
  # kept the few models loaded so far (every page 404 for the process's life);
  # loading what's loaded already does nothing
  def registry
    @registry ||= begin
      Rails.application.eager_load!
      # only models their name leads back to: a class without a constant
      # (built at runtime, e.g. in tests) can't be addressed, audited by
      # name or cached (MemoryStore marshals cached queries)
      ActiveRecord::Base.descendants.select { |m| m.respond_to?(:vs_scaffolded?) && m.vs_scaffolded? && VueScaffold.named_model?(m) }
                        .to_h { |m| [ m.vs_path, m ] }
    end
  end

  # The models a polymorphic belongs_to of `model` may point at: those
  # declaring it (a has_many or has_one `as:` its name, to `model`). Its
  # form offers these; its grants come down from these, an empty table's
  # too (not only the types stored so far).
  def polymorphic_parents(model, name)
    (@polymorphic_parents ||= {})[[ model.name, name.to_sym ]] ||= registry.values.select do |other|
      other.reflect_on_all_associations.any? { |a| %i[has_many has_one].include?(a.macro) && a.options[:as]&.to_sym == name.to_sym && (a.klass == model rescue false) }
    end.sort_by(&:name)
  end

  def reset! = (@registry = @polymorphic_parents = nil)
end
