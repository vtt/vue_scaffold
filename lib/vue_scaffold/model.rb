module VueScaffold
  # Model side of the scaffold. A model declares itself with
  #
  #   scaffold :auditing, :commenting   # optional features
  #   def self.vs_config = { ... }       # per-model configuration
  #
  # and may define per-action authorization (`<action>_authorized_for?`), list
  # columns (module ScaffoldColumns: `<singular>_<col>_column`, `..._form_column`,
  # `..._show_column`) and custom actions (module ScaffoldActions: `action_<name>`).
  # VueScaffold::Handler runs these for a request, independent of the transport.
  module Model
    # Scaffold configs by [model name, locale, translation version], frozen
    # (Model.vs_normalized_config). One per model and locale is kept: storing
    # a newer version drops the older ones. Cleared with VueScaffold.config.cache.
    CONFIGS = Concurrent::Map.new

    def self.store_config(key, config)
      name, locale, = key
      CONFIGS.each_key { |k| CONFIGS.delete(k) if k[0] == name && k[1] == locale && k != key }
      CONFIGS[key] = config
    end

    # model name => its secret columns (vs_config secrets:), read on every audited save
    SECRETS = Concurrent::Map.new
    # model name => its text columns, plain or editor (VueScaffold::SafeHtml), read on every save
    TEXT_COLUMNS = Concurrent::Map.new
    # model name => its unique columns (VueScaffold::Serialization.unique_indexes)
    UNIQUE_INDEXES = Concurrent::Map.new
    # table name => its foreign keys (VueScaffold::Auditable.dependent_of: what a delete does)
    FOREIGN_KEYS = Concurrent::Map.new
    # model name => { column => the names that are the same column (column_aliases) }
    COLUMN_ALIASES = Concurrent::Map.new

    # A model's vs_config is code: one that raises, or doesn't give a Hash,
    # stops the app at boot (and on each reload in development), naming the
    # model, rather than leaving it running on a config that isn't there
    # (no editor columns to sanitize, no secrets kept out of the trail, ...).
    # A database not there yet (db:create, db:setup) or not migrated yet (a
    # new server's first db:migrate): configs that read it can't be checked;
    # skipped then, checked at the next boot that has one.
    def self.check_configs!
      VueScaffold::Paths.registry.each_value do |model|
        config = begin
          model.vs_config
        rescue StandardError, ScriptError => e
          return database_not_ready(model, e) if database_not_ready?(e)
          raise VueScaffold::ConfigError, "#{model.name}.vs_config raised #{e.class}: #{e.message}"
        end
        raise VueScaffold::ConfigError, "#{model.name}.vs_config must return a Hash (it gave #{config.class})" unless config.nil? || config.is_a?(Hash)
      end
      VueScaffold::Models::Permission.check_model_permissions! # (a model's own permissions: never a global one)
    rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished => e
      database_not_ready(nil, e)
    end

    # an error that says the database isn't there, or its tables aren't yet
    def self.database_not_ready?(error)
      return true if error.is_a?(ActiveRecord::NoDatabaseError) || error.is_a?(ActiveRecord::ConnectionNotEstablished)
      error.is_a?(ActiveRecord::StatementInvalid) && defined?(PG::UndefinedTable) && error.cause.is_a?(PG::UndefinedTable)
    end

    def self.database_not_ready(model, error)
      Rails.logger&.warn("vue_scaffold: configs not checked (the database isn't ready: #{error.class}#{" in #{model.name}.vs_config" if model}); checked at the next boot")
      nil
    end

    # A column and the names that are the same column to column rules: an
    # association's foreign key (and type), a foreign key's association.
    # ['project'] -> ['project', 'project_id']; ['project_id'] -> ['project_id', 'project']
    # A select's search, order and searched columns (the defaults of a
    # model's vs_select_search, vs_select_order, vs_select_search_columns;
    # for any model, one without `scaffold` too)
    def self.select_search(model, query, text)
      words = text.to_s.split.first(5)
      return query if words.empty?
      columns = model.respond_to?(:vs_select_search_columns) ? model.vs_select_search_columns : select_search_columns(model)
      quote = ->(column) { "#{model.quoted_table_name}.#{model.connection.quote_column_name(column)}" }
      words.reduce(query) do |found, word|
        matches = columns.map { |column| "#{quote.(column)}::text ILIKE :like" }
        matches << "#{quote.(model.primary_key)}::text = :word" if model.primary_key
        found.where(matches.join(' OR '), like: "%#{model.sanitize_sql_like(word)}%", word: word)
      end
    end

    def self.select_search_columns(model)
      files = VueScaffold::Attachments.columns(model).keys
      encrypted = model.respond_to?(:encrypted_attributes) ? Array(model.encrypted_attributes).map(&:to_s) : []
      model.columns.filter_map do |column|
        next unless %i[string text citext].include?(column.type)
        next if files.include?(column.name) || encrypted.include?(column.name) || column.name.match?(/password|digest|token|secret|otp|salt|key\z/)
        column.name
      end
    end

    def self.select_order(model)
      column = %w[name title label display_name login email mail address subject].find { |name| model.column_names.include?(name) } || model.primary_key
      model.arel_table[column].asc
    end

    # the model orders its select by its label itself (vs_select_order of its own)
    def self.own_select_order?(model) = model.respond_to?(:vs_select_order) && model.method(:vs_select_order).owner != VueScaffold::Model::ClassMethods

    def self.column_aliases(model, col)
      col = col.to_s
      return [ col ] unless model.respond_to?(:reflect_on_all_associations)
      COLUMN_ALIASES.compute_if_absent(model.name) do
        model.reflect_on_all_associations(:belongs_to).each_with_object({}) do |assoc, map|
          names = [ assoc.name.to_s, assoc.foreign_key.to_s, (assoc.foreign_type.to_s if assoc.polymorphic?) ].compact
          names.each { |name| map[name] = names }
        end.freeze
      end[col] || [ col ]
    end

    def self.clear_configs
      CONFIGS.clear
      SECRETS.clear
      TEXT_COLUMNS.clear
      UNIQUE_INDEXES.clear
      FOREIGN_KEYS.clear
      COLUMN_ALIASES.clear
      if defined?(VueScaffold::Models::Permission::OWN_NAMES)
        VueScaffold::Models::Permission::OWN_NAMES.clear
        VueScaffold::Models::Permission::ANCESTORS.clear
      end
    end

    extend ActiveSupport::Concern

    # `scaffold` macro, available on every Active Record model.
    module Macro
      def scaffold(*features)
        include VueScaffold::Model
        vs_scaffold(*features)
      end
    end

    # The built-in actions of a config's `actions`; the others are custom.
    CRUD_ACTIONS = %w[create list update delete show mark].freeze

    # Export and import of models that include VueScaffold::Serializable
    # (files: served over HTTP; VueScaffold::SerializationController).
    SERIALIZATION_ACTIONS = %w[serialize serialize_all serialize_download deserialize deserialize_overwrite].freeze # (serialize_download: an export made in the background, ExportJob)

    # Maps a controller/route action name to its scaffold action.
    # Column types left out of default forms and lists: their values are
    # structures (JSON, key/value pairs, geometry) or computed (a search
    # vector). Show and edit them with column hooks.
    CUSTOM_TYPES = %i[jsonb json hstore tsvector point line lseg box path polygon circle].freeze

    # Types that take another type's input (and search, and output).
    TYPE_ALIASES = { timestamptz: :datetime, citext: :string, money: :decimal, oid: :integer, xml: :text }.freeze

    # Range types and what their bounds are
    RANGE_TYPES = { int4range: 'integer', int8range: 'integer', numrange: 'decimal', daterange: 'date', tsrange: 'datetime', tstzrange: 'datetime' }.freeze

    # A column's value as the client takes it: a range as { from, to,
    # exclusive } (an open end nil; a discrete range's end inclusive: [1,11)
    # is 1 to 10), anything else as it is
    def self.client_value(model, col, value)
      return value unless value.is_a?(Range) && RANGE_TYPES.key?(model.columns_hash[col.to_s]&.type)
      bound = ->(b) { b.nil? || (b.respond_to?(:infinite?) && b.infinite?) ? nil : b }
      from, to = bound.(value.begin), bound.(value.end)
      exclusive = value.exclude_end? && !to.nil?
      if exclusive && (to.is_a?(Integer) || to.is_a?(Date) && !to.is_a?(DateTime)) # discrete: the last value in it
        to -= 1
        exclusive = false
      end
      as = ->(b) { b.is_a?(Time) || b.is_a?(DateTime) ? b.utc.iso8601(3) : (b.is_a?(Date) ? b.iso8601 : (b.is_a?(BigDecimal) ? b.to_s('F') : b)) }
      { 'from' => as.(from), 'to' => as.(to), 'exclusive' => exclusive }
    end

    # A range as PostgreSQL writes it ("[1,11)", "(,2026-02-01]"): what the
    # audit trail and exports keep, and what a range column takes back
    def self.range_text(value)
      bound = ->(b) { b.nil? || (b.respond_to?(:infinite?) && b.infinite?) ? nil : b }
      from, to = bound.(value.begin), bound.(value.end)
      text = ->(b) { b.is_a?(Time) || b.is_a?(DateTime) ? b.utc.iso8601(6) : (b.is_a?(BigDecimal) ? b.to_s('F') : b.to_s) }
      "#{from.nil? ? '(' : '['}#{text.(from) unless from.nil?},#{text.(to) unless to.nil?}#{to.nil? || value.exclude_end? ? ')' : ']'}"
    end

    # The input an array's items get
    def self.array_item_kind(type)
      case type
      when :integer, :bigint then 'integer'
      when :float, :decimal then 'decimal'
      when :date then 'date'
      when :datetime, :timestamp then 'datetime'
      when :time then 'time'
      when :enum then 'select'
      else 'string'
      end
    end

    # A column's limits from its SQL type, as input options: maxlength for
    # varchar(n); minimum/maximum (and step, precision: decimal places) for
    # decimal(p,s); minimum/maximum for an integer type's range
    def self.schema_limits(column, type)
      case column.type
      when :string
        column.limit ? { 'maxlength' => column.limit } : {}
      when :decimal
        return {} unless column.precision
        scale = column.scale.to_i
        largest = (BigDecimal(10)**(column.precision - scale)) - (BigDecimal(10)**-scale)
        { 'minimum' => -largest.to_f, 'maximum' => largest.to_f, 'step' => (BigDecimal(10)**-scale).to_f, 'precision' => scale }
      when :integer, :bigint
        bits = 8 * (column.limit || 4)
        { 'minimum' => -(2**(bits - 1)), 'maximum' => (2**(bits - 1)) - 1 }
      when :oid
        { 'minimum' => 0, 'maximum' => (2**32) - 1 }
      else
        {}
      end
    end

    # A PostgreSQL enum type's values, in their order
    def self.pg_enum_values(connection, sql_type)
      connection.select_values(ActiveRecord::Base.sanitize_sql([ 'SELECT enumlabel FROM pg_enum WHERE enumtypid = to_regtype(?)::oid ORDER BY enumsortorder', sql_type ]))
    end

    def self.vs_action(action_name)
      case action_name.to_s
      when 'index' then 'list'
      when 'destroy' then 'delete'
      when 'new' then 'create'
      when 'edit' then 'update'
      else action_name.to_s
      end
    end

    # The scaffolded model behind a controller path (e.g. 'email/domains', or
    # 'vue_scaffold/users' for a gem controller that declares its model).
    def self.model_for(controller_path, resolve_controller: true)
      if resolve_controller
        controller = "#{controller_path.to_s.camelize}Controller".safe_constantize
        return controller.vs_model if controller.respond_to?(:vs_model)
      end
      model = VueScaffold::Paths.registry[controller_path.to_s] || controller_path.to_s.classify.safe_constantize # by path: also the gem's own (users: VueScaffold::User)
      model if model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded?
    end

    class_methods do
      def vs_scaffold(*features)
        features = features.map(&:to_sym)
        # what visitors (nobody signed in) may do is granted to the built-in
        # Anonymous group, like any group's permissions, not declared here
        raise ArgumentError, "#{name}: scaffold :public is gone: grant the Anonymous group what visitors may do (read, comment, ...)" if features.include?(:public)
        @vs_scaffolded = true
        @vs_features = features
        # authorization: the gem's permissions by default (VueScaffold::Authorizable),
        # visitors included (the Anonymous group's); `scaffold :private` leaves
        # it to the model (its own authorized_query / authorized_for?, or
        # Authorizable included by hand). A model with no rules at all is for
        # site admins only (vs_unruled?).
        if !@vs_features.include?(:private) && !include?(VueScaffold::Authorizable) && !respond_to?(:authorized_query)
          include VueScaffold::Authorizable
        end
        # the audit trail (who created/updated each record: the gem's
        # __vs_data__ column, added to the table here when missing) and the
        # recycle bin
        # every write during a request authorized for the user signed in
        include VueScaffold::WriteGuard unless include?(VueScaffold::WriteGuard)
        include VueScaffold::SafeHtml unless include?(VueScaffold::SafeHtml)
        include VueScaffold::Auditable if @vs_features.include?(:auditing) && !include?(VueScaffold::Auditable)
        extend VueScaffold::Model::Recyclable if @vs_features.include?(:auditing)
        # comments on records (the "notes" association)
        include VueScaffold::Commentable if @vs_features.include?(:commenting) && !include?(VueScaffold::Commentable)
        # live update signals to clients watching this model
        after_create_commit { VueScaffold::Live.changed(self, 'created') }
        after_update_commit { VueScaffold::Live.changed(self, 'updated') }
        after_destroy_commit { VueScaffold::Live.changed(self, 'deleted') }
      end

      def vs_scaffolded? = !!@vs_scaffolded
      def vs_features = @vs_features || []
      # no rules at all (no authorized_for?, no authorized_query, e.g.
      # scaffold :private with nothing defined): site admins only
      def vs_unruled? = !respond_to?(:authorized_for?) && !respond_to?(:authorized_query)

      def vs_config = {}

      # Base query for the list action before authorization; nil means unscoped.
      # (May also take user:, the person listing.)
      def vs_list_scope(nesting:, params:) = nil

      # A form's select of this model's records, when there are more than
      # config.select_limit (its search box asks the server): those matching
      # `text`, each of its words in one of vs_select_search_columns (or the
      # whole id). Override for a label made of other things (an address:
      # its name and its domain's).
      def vs_select_search(query, text) = VueScaffold::Model.select_search(self, query, text)

      # What a select's search looks in: the text columns, none secret (a
      # password's, a token's, an encrypted one) nor a file
      def vs_select_search_columns = VueScaffold::Model.select_search_columns(self)

      # A searched select's order (the first of them sent): by its name, or
      # what serves as one, else by id
      def vs_select_order = VueScaffold::Model.select_order(self)

      # The columns a create or update form shows and its save takes
      # (action 'create' or 'update'; columns: its config's; record: the one
      # edited, nil on create; nesting: the nested list it's in, or nil)
      def vs_form_columns(_action, columns, record:, nesting:) = columns

      # A tree's list (its parent its own model, by parent_id): its top rows
      # for `user`, those with no parent or a parent they may not read (their
      # own top: a group manager sees their groups, not an empty list); the
      # rest open from Children. Searching, nested, or one row refreshed: every
      # row (a search finds a match at any depth). Use it as vs_list_scope.
      def vs_tree_roots(nesting:, params:, user: nil)
        return nil unless nesting.nil? && !params.key?('id')
        return nil if vs_searching?(params)
        roots = unscoped.where(parent_id: nil)
        return roots unless user && respond_to?(:authorized_query)
        readable = authorized_query(user)
        return roots if VueScaffold.denied_query?(readable)
        roots.or(unscoped.where.not(parent_id: readable.unscope(:order, :select, :includes, :preload, :eager_load).select(primary_key)))
      end

      # a list request that searches (the client's _searching_: text or columns)
      def vs_searching?(params)
        searching = params['_searching_']
        searching = (JSON.parse(searching) rescue {}) if searching.is_a?(String)
        searching = searching.to_unsafe_h if searching.respond_to?(:to_unsafe_h)
        return false unless searching.is_a?(Hash)
        searching['text'].to_s.strip.present? || (searching['columns'].is_a?(Hash) && searching['columns'].values.any?(&:present?))
      end

      # Whether a change also signals 'related' on the parent records (off for
      # records that describe their parent, like audit entries, which
      # accompany a change the parent already signals).
      def vs_live_parents? = true

      # Columns visitors never see (lists, show, search, sorting, the recycle
      # bin): who made a change. A visitor is anonymous, and sees others'
      # changes anonymously too. Add an app's own (an author column) with
      # super + [ 'author' ].
      def vs_visitor_hidden_columns = %w[created_by updated_by]

      # Path of the model's scaffold (VueScaffold::Paths): "email/domains".
      def vs_path = model_name.collection

      # Actions served over HTTP only (uploads, downloads, links in emails);
      # the socket answers them 405 and the client repeats them over HTTP.
      def vs_http_actions = []
      # HTTP-only actions a browser opens as a link (a file download): the
      # only ones answered to a request that isn't JSON (VueScaffold::Controller),
      # authorized all the same
      def vs_download_actions = []
      def vs_http_only?(action, id = nil) = vs_builtin_http_actions.include?(action.to_s) || vs_http_actions.include?(action.to_s) || vs_download_actions.include?(action.to_s)

      # Built-in actions served over HTTP: export and import (files).
      def vs_builtin_http_actions = (vs_serializable? ? VueScaffold::Model::SERIALIZATION_ACTIONS : []) + (VueScaffold::Attachments.any?(self) ? %w[attachment] : []) + (vs_csv_download? ? %w[download_csv] : []) + (vs_csv_upload? ? %w[upload_csv] : [])
      def vs_serializable? = include?(VueScaffold::Serializable)
      # the list as a spreadsheet (list: { csv: true }): Handler::CsvDownload
      def vs_csv_download? = !Thread.current[:vs_action_permission] && vs_normalized_config.dig('actions', 'download_csv').is_a?(Hash)
      # a spreadsheet uploaded into the list (list: { csv_upload: }): Handler::CsvUpload
      def vs_csv_upload? = !Thread.current[:vs_action_permission] && vs_normalized_config.dig('actions', 'upload_csv').is_a?(Hash)

      # URLs of the model's actions, for configs and responses.
      def vs_collection_path(action = nil, locale: I18n.locale) = VueScaffold::Paths.collection(self, action, locale: locale)
      def vs_member_path(action = nil, id: ':id', locale: I18n.locale) = VueScaffold::Paths.member(self, id, action, locale: locale)

      # Deleted records (top-level 'deleted' audits) of this model that `user`
      # may see in the recycle bin under `permission` ('recycle', 'recover',
      # 'expunge'): admins all; models in the permission framework, those
      # placed where the user holds the permission (a model-wide grant, or
      # the parent they belonged to, as for creating records there). Models
      # with their own rules (VueScaffold::NON_PERMISSIBLES) override this
      # where the class-level rule is not enough.
      def recycle_scope(user, audits, permission = 'recycle')
        user = VueScaffold.principal(user)
        user = user.simulated_user if user.respond_to?(:simulated_user) && user.simulated_user
        return audits.none unless VueScaffold.principal?(user) && user.enabled
        return audits if user.admin?
        return audits if VueScaffold::NON_PERMISSIBLES.include?(name)
        # a model with its own authorization (scaffold :private) defines its
        # own recycle_scope; without one, its deleted records are admins' only
        return audits.none unless respond_to?(:get_query, true)
        permission = permission.to_s
        permissions = VueScaffold.cache_fetch('permissions', permission, user.authorization_cache_key) { VueScaffold::Permission.unscoped.where(enabled: true, name: permission, group_id: user.grant_group_ids).to_a }
        model_wide = permissions.select { |p| p.item_type == name && p.item_id.nil? }
        return audits.none if model_wide.any? { |p| !p.permissible_self }
        return audits if model_wide.any?(&:permissible_self)
        options = { user: user, permission: permission, permissions: permissions }
        attribute = ->(column) { "(audits.data -> 'attributes' ->> #{connection.quote(column.to_s)})" }
        scope_sql = lambda do |klass|
          next if const_defined?(:SKIP_AUTHORIZATIONS) && const_get(:SKIP_AUTHORIZATIONS).include?(klass)
          next unless VueScaffold.rules_pass_down?(klass) # (the platform's models: nothing)
          scope = klass.send(:get_query, options.dup, [ name ])
          scope.select(Arel.sql("CAST(#{klass.quoted_table_name}.#{connection.quote_column_name(klass.primary_key)} AS text)")).to_sql unless VueScaffold.denied_query?(scope)
        end
        conditions = reflect_on_all_associations(:belongs_to).flat_map do |assoc|
          if assoc.polymorphic?
            audits.distinct.pluck(Arel.sql(attribute.(assoc.foreign_type))).compact.filter_map do |type|
              klass = type.safe_constantize
              sql = klass && scope_sql.(klass)
              "(#{attribute.(assoc.foreign_type)} = #{connection.quote(type)} AND #{attribute.(assoc.foreign_key)} IN (#{sql}))" if sql
            end
          else
            sql = scope_sql.(assoc.klass)
            sql ? [ "#{attribute.(assoc.foreign_key)} IN (#{sql})" ] : []
          end
        end
        conditions.empty? ? audits.none : audits.where(conditions.join(' OR '))
      end

      # Final sort keys appended to every list ordering, so rows with equal
      # sort values keep a stable order (and paging never repeats or skips).
      def vs_sort_tie_breakers
        breakers = []
        breakers << { 'created_at' => 'asc' } if columns_hash.key?('created_at')
        breakers << { primary_key => 'asc' }
      end

      # A custom action that declares a permission (actions: { archive:
      # { permission: 'archive' } }) and has no <action>_authorized_for? of its
      # own is allowed when the user holds that permission: on the record for
      # a row, or for the model (offered at all). Any permission name works.
      def vs_action_permission(method_name)
        action = method_name.to_s[/\A(\w+)_authorized_for\?\z/, 1]
        return if action.nil? || VueScaffold::Model::CRUD_ACTIONS.include?(action)
        return if Thread.current[:vs_action_permission] # asked while the config is being built
        begin
          Thread.current[:vs_action_permission] = true
          declared = vs_normalized_config.dig('actions', action)
        ensure
          Thread.current[:vs_action_permission] = nil
        end
        declared['permission'].to_s.presence if declared.is_a?(Hash)
      end

      def respond_to_missing?(method_name, include_private = false)
        (method_name.to_s.end_with?('_authorized_for?') && vs_scaffolded? && vs_action_permission(method_name)) ? true : super
      end

      def method_missing(method_name, *args, &block)
        permission = method_name.to_s.end_with?('_authorized_for?') && vs_scaffolded? && vs_action_permission(method_name)
        return super unless permission
        user, record, options = args
        target = record || self
        # export and import of the models outside the permission framework
        # (NON_PERMISSIBLES: users, groups, notes, ...): site admins only
        return VueScaffold.admin_user?(user) if %w[serialize deserialize].include?(permission) && VueScaffold::NON_PERMISSIBLES.include?(name)
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless target.respond_to?(:authorized_for?)
        target.authorized_for?(user, permission, options || {})
      end

      # Upload CSV (list: { csv_upload: }, Handler::CsvUpload): offered to
      # whoever reads the list and could use its form, creating (model-wide,
      # or under the nesting's parent) or updating rows of it. Proves nothing
      # about any row: each is authorized as its form save. No permission of
      # its own, on purpose: a declared one would be what its writes are
      # judged by (WriteGuard), and they must be judged as create and update.
      def upload_csv_authorized_for?(user, record = nil, options = {})
        return false unless vs_csv_upload?
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        options ||= {}
        parent = options[:nesting_parent]
        return false if parent.respond_to?(:authorized_for?) && !parent.authorized_for?(user, 'read')
        return true unless respond_to?(:authorized_for?)
        return false unless authorized_for?(user, 'read')
        create_authorized_for?(user, parent, options.except(:constraints)) || authorized_for?(user, 'update')
      end

      def create_authorized_for?(user, nesting_parent_record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (nesting_parent_record || self).respond_to?(:authorized_for?)
        (nesting_parent_record || self).authorized_for?(user, 'create', options)
      end

      def list_authorized_for?(user, record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (record || self).respond_to?(:authorized_for?)
        (record || self).authorized_for?(user, 'read', options)
      end

      def delete_authorized_for?(user, record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (record || self).respond_to?(:authorized_for?)
        (record || self).authorized_for?(user, 'delete', options)
      end

      def show_authorized_for?(user, record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (record || self).respond_to?(:authorized_for?)
        (record || self).authorized_for?(user, 'read', options)
      end

      def update_authorized_for?(user, record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (record || self).respond_to?(:authorized_for?)
        (record || self).authorized_for?(user, 'update', options)
      end

      # Feature merges, applied in the order the controller concerns used to
      # apply them (Auditing, then Commenting); each keeps the old behavior of
      # leaving the config as-is if it raises.
      #
      # Their list columns come after the model's own. Without a list order of
      # the model's (vs_config list: columns), the list ends with Notes,
      # audits, updated_by, updated_at; with one, its columns stay where it
      # puts them and only the columns added here follow, in that order.
      def vs_config_merge(config)
        listed = config['list']['columns'].map(&:to_s)
        config = (VueScaffold::Model::Recyclable.vs_config_merge(config) rescue config) if vs_features.include?(:auditing)
        config = (VueScaffold::Model.commenting_config_merge(config) rescue config) if vs_features.include?(:commenting)
        columns = config['list']['columns']
        if vs_list_order?
          own = columns.select { |col| listed.include?(col.to_s) }
          added = VueScaffold::Model.trailing_order(columns.reject { |col| listed.include?(col.to_s) })
          config['list']['columns'] = own + added
        else
          config['list']['columns'] = VueScaffold::Model.trailing_order(columns)
        end
        config
      end

      # whether the model's vs_config gives the list's columns (its order)
      def vs_list_order?
        raw = vs_config || {}
        list = raw[:list] || raw['list']
        list.is_a?(Hash) && (list[:columns] || list['columns']).is_a?(Array)
      end

      # The model's scaffold config, built once per locale and translation
      # version and kept frozen in this process (VueScaffold::Model::CONFIGS):
      # read a dozen times or more per request, it is never copied. Callers
      # that change it work on a copy (deep_dup).
      def vs_normalized_config
        version = VueScaffold.config.cache_version.call
        key = [ self.name, I18n.locale, version ]
        VueScaffold::Model::CONFIGS[key] || VueScaffold::Model.store_config(key, VueScaffold.deep_freeze(vs_build_normalized_config))
      end

      # Columns that hold secrets (password digests, tokens, keys), declared
      # in vs_config as `secrets: [ :password_digest, :tokens ]`: never
      # written to the audit trail, so never restored or recovered either.
      def vs_secret_columns
        VueScaffold::Model::SECRETS.compute_if_absent(name) do
          config = vs_config || {}
          Array(config[:secrets] || config['secrets']).map(&:to_s).freeze
        end
      end

      def vs_build_normalized_config
        begin
          model = self
          config = (self.vs_config || {}).deep_stringify_keys # (a broken one stops the app at boot: Model.check_configs!)
          config.delete('menu') # menus are kept in the Menu table (VueScaffold::Menus)
          config.delete('secrets') # server only (vs_secret_columns)
          config['model'] ||= model.name
          config['route_key'] = model.model_name.route_key
          config['route_path'] = model.vs_collection_path
          config['label'] ||= VueScaffold.human_model_name(model, count: 2)
          config['label'] = I18n.t(config['label'].to_s) if config['label'].is_a?(Symbol)
          # setup attribute columns information
          unique_columns = ActiveRecord::Base.connection.indexes(model.table_name).map {|index| index.columns if index.unique && index.columns.count == 1 }.compact.flatten
          config['columns'] ||= {}
          model.columns_hash.each do |k,v|
            next if k == VueScaffold::Auditable::COLUMN # the gem's own (who created/updated, files' names and types), never on screen
            config['columns'][k] ||= {}
            config['columns'][k]['unique'] = unique_columns.include?(k)
            # types that take another's input: timestamptz a date-time, citext
            # text, money a decimal (2 places), oid an integer, xml long text
            type = VueScaffold::Model::TYPE_ALIASES[v.type] || v.type
            config['columns'][k]['type'] = type
            config['columns'][k]['array'] = v.array
            config['columns'][k]['required'] = !v.null unless config['columns'][k].key?('required') # (declared: the model's say, e.g. a nullable column a form must fill)
            # arrays are searched as their values joined by spaces
            config['columns'][k]['search_sql'] ||= (v.array ? "array_to_string(#{model.table_name}.#{k}, ' ')" : "#{model.table_name}.#{k}")
            config['columns'][k]['sortable'] = true unless config['columns'][k].key?('sortable')
            column_options = -> { config['columns'][k]['options'] ||= {} } # created only when something goes in
            if v.array && !config['columns'][k].key?('form_ui')
              # a list editor (one field per item, of the items' type: number,
              # date or date-time picker, a select of an enum's values, text
              # with a format), searched as text
              config['columns'][k]['form_ui'] = :array
              config['columns'][k]['search_ui'] ||= :array # has an item; contains (its items as text)
              options = (config['columns'][k]['options'] ||= {})
              options['array_of'] ||= VueScaffold::Model.array_item_kind(type)
              if v.type == :enum
                options['select'] ||= VueScaffold::Model.pg_enum_values(model.connection, v.sql_type.delete_suffix('[]')).to_h { |value| [ value, I18n.t("activerecord.attributes.#{model.model_name.i18n_key}.#{k.pluralize}.#{value}", default: value.humanize) ] }
                options['strict_select'] = true
              end
            end
            # the column's own limits: varchar(n) a length, decimal(p,s) its
            # digits, integers their type's range (checked as typed and on save)
            VueScaffold::Model.schema_limits(v, type).each { |key, value| column_options.call[key] = value unless column_options.call.key?(key) } if config['columns'][k]['form_ui'].to_s != 'file' && !model.defined_enums.key?(k) # (a Rails enum takes its keys)
            if (enum = model.defined_enums[k]) && !config['columns'][k].key?('form_ui')
              # a Rails enum: a select of its keys (what the attribute reads
              # and takes), labeled by activerecord.attributes.<model>.<attrs>.<key>
              config['columns'][k]['form_ui'] = :select
              config['columns'][k]['search_ui'] ||= :select
              column_options.call['select'] ||= enum.keys.to_h { |key| [ key, I18n.t("activerecord.attributes.#{model.model_name.i18n_key}.#{k.pluralize}.#{key}", default: key.humanize) ] }
              column_options.call['strict_select'] = true # only its keys (Rails refuses others with an error)
            elsif v.type == :enum && !v.array && !config['columns'][k].key?('form_ui')
              # a PostgreSQL enum: a select of its values (in their order),
              # labeled like a Rails enum's; compared as text
              config['columns'][k]['form_ui'] = :select
              config['columns'][k]['search_ui'] ||= :select
              column_options.call['select'] ||= VueScaffold::Model.pg_enum_values(model.connection, v.sql_type).to_h { |value| [ value, I18n.t("activerecord.attributes.#{model.model_name.i18n_key}.#{k.pluralize}.#{value}", default: value.humanize) ] }
              column_options.call['strict_select'] = true # only its values (the database refuses others)
              config['columns'][k]['search_sql'] = "#{model.table_name}.#{k}::text" if config['columns'][k]['search_sql'] == "#{model.table_name}.#{k}"
            elsif v.type == :interval && !config['columns'][k].key?('form_ui')
              # an interval: hours, minutes and seconds; searched in seconds
              config['columns'][k]['form_ui'] = :duration
              config['columns'][k]['search_ui'] ||= :duration
              config['columns'][k]['search_sql'] = "EXTRACT(EPOCH FROM #{model.table_name}.#{k})" if config['columns'][k]['search_sql'] == "#{model.table_name}.#{k}"
            end
            # a file: a bytea column, or a text column declared form_ui: :file (base64)
            if !v.array && (config['columns'][k]['form_ui'].to_s == 'file' || (v.type == :binary && !config['columns'][k].key?('form_ui')))
              config['columns'][k]['form_ui'] = :file
              VueScaffold::Attachments.configure(model, k, v, config['columns'][k])
            end
            # values with a format of their own: checked as typed and on save (an array's items each)
            column_options.call['format'] ||= v.type.to_s if %i[inet cidr macaddr uuid].include?(v.type)
            if VueScaffold::Model::RANGE_TYPES.key?(v.type) && !v.array && !config['columns'][k].key?('form_ui')
              # a range: from and to (either open), of numbers, dates or date-times
              config['columns'][k]['form_ui'] = :range
              config['columns'][k]['search_ui'] ||= :range # contains a value, overlaps a span
              column_options.call['range_of'] ||= VueScaffold::Model::RANGE_TYPES[v.type]
            end
            if %i[bit bit_varying].include?(v.type) && !v.array
              # 0s and 1s: bit(n) exactly n of them, bit varying(n) at most n
              column_options.call['format'] ||= v.type.to_s
              column_options.call['bit_length'] ||= v.limit if v.limit
            end
            if v.type == :money
              column_options.call['precision'] ||= 2
              config['columns'][k]['search_sql'] = "#{model.table_name}.#{k}::numeric" if config['columns'][k]['search_sql'] == "#{model.table_name}.#{k}" # compared with numbers
            end
            # a generated column (GENERATED ALWAYS AS ... STORED): computed by
            # the database, never written (left out of forms, refused if sent)
            if v.respond_to?(:virtual?) && v.virtual?
              config['columns'][k]['generated'] = true
              column_options.call['readonly'] = true
            end
            unless config['columns'][k].key?('form_ui')
              config['columns'][k]['form_ui'] = case type
              when :float, :decimal
                :decimal
              when :integer, :bigint
                :integer
              when :date then :date # each its own picker (VsInputDatetime)
              when :time then :time
              when :datetime, :timestamp
                :datetime
              when :boolean
                :checkbox
              when :text
                :text
              when :json, :jsonb # (left out of default forms: listed, a JSON editor)
                :json
              else
                :string
              end
            end
            config['columns'][k]['search_ui'] ||= :string if config['columns'][k]['form_ui'].to_s == 'json' # its text
            config['columns'][k]['search_ui'] = config['columns'][k]['form_ui'] unless config['columns'][k].key?('search_ui')
            # number inputs search with number operators (between, =, >, ...)
            config['columns'][k]['search_ui'] = :number if %w[integer decimal].include?(config['columns'][k]['search_ui'].to_s)
            if config['columns'][k]['search_ui'].nil?
              config['columns'][k]['search_ui'] = case type
              when :float, :decimal, :integer, :bigint
                :number
              when :date
                :date
              when :datetime, :timestamp
                :datetime
              when :time
                :time
              when :boolean
                :checkbox
              else
                :string
              end
            end
          end
          # setup association columns information
          model.reflect_on_all_associations.each do |assoc|
            config['columns'][assoc.name.to_s] ||= {}
            config['columns'][assoc.name.to_s]['label'] ||= model.human_attribute_name(assoc.name, count: assoc.macro == :has_many ? 2 : 1)
            config['columns'][assoc.name.to_s]['label'] = I18n.t(config['columns'][assoc.name.to_s]['label'].to_s) if config['columns'][assoc.name.to_s]['label'].is_a?(Symbol)
            config['columns'][assoc.name.to_s]['ui'] ||= :string
            config['columns'][assoc.name.to_s]['association'] = {
              'multiple' => assoc.macro == :has_many,
              'route_path' => (assoc.klass.vs_scaffolded? ? assoc.klass.vs_collection_path : nil rescue nil),
              'model' => (assoc.klass.name rescue nil)
            }
            config['columns'][assoc.name.to_s]['association']['polymorphic'] = true if assoc.options[:polymorphic]
            if assoc.macro == :has_many
              # searched by how many (a number), and by their names where its search_sql says them (Handler#children_count_condition)
              config['columns'][assoc.name.to_s]['search_ui'] ||= :count
              config['columns'][assoc.name.to_s]['search_names'] = config['columns'][assoc.name.to_s]['search_sql'].present?
              config['columns'][assoc.name.to_s]['css_class'] ||= 'vs-center'
              config['columns'][assoc.name.to_s]['sortable'] = true unless config['columns'][assoc.name.to_s].key?('sortable')
            else
              if assoc.macro == :belongs_to
                config['columns'][assoc.name.to_s]['form_ui'] ||= :select
                config['columns'][assoc.name.to_s]['required'] = !assoc.options[:optional]
              end
              config['columns'][assoc.name.to_s]['sortable'] = config['columns'][assoc.name.to_s].key?('sort_sql') unless config['columns'][assoc.name.to_s].key?('sortable')
            end
            config['columns'][assoc.name.to_s]['options'] ||= {}
          end

          # file columns keep their names, types and sizes in __vs_data__ (VueScaffold::Attachments)
          VueScaffold::Auditable.ensure_column(model) if config['columns'].any? { |_, c| c['form_ui'].to_s == 'file' }
          # create action
          config['create'] ||= {}
          unless config['create'].key?('columns')
            cols = []
            config['columns'].each do |col, col_params|
              next if ['id', 'lock_version', 'created_at', 'updated_at'].include?(col) || VueScaffold::Model::CUSTOM_TYPES.include?(col_params['type']) || col_params['generated'] || model.vs_secret_columns.include?(col)
              cols << col.to_sym if col_params.key?('form_ui')
            end
            config['create']['columns'] = cols
          end
          config['create']['groups'] ||= []
          config['create']['groups'].each do |group|
            group['label'] = I18n.t(group['label'].to_s) if group['label'].is_a?(Symbol)
          end
          # update action
          config['update'] ||= {}
          config['update']['columns'] = config['create']['columns'] unless config['update'].key?('columns')
          config['update']['groups'] = config['create']['groups'] unless config['update'].key?('groups')
          config['update']['groups'].each do |group|
            group['label'] = I18n.t(group['label'].to_s) if group['label'].is_a?(Symbol)
          end
          config['update']['execjs'] = config['create']['execjs'] if config['create'].key?('execjs') && !config['update'].key?('execjs')
          # list action
          config['list'] ||= {}
          unless config['list'].key?('columns')
            cols = []
            config['columns'].each do |col, col_params|
              next if ['id', 'lock_version', 'created_at', 'updated_at'].include?(col) || col.ends_with?('_id') || VueScaffold::Model::CUSTOM_TYPES.include?(col_params['type']) || model.vs_secret_columns.include?(col)
              cols << col.to_sym if col_params.key?('ui') || col_params.key?('form_ui') # (a column's ui comes from its form_ui further down)
            end
            config['list']['columns'] = cols
          end
          config['list']['columns'] << :permissions if !config['list']['columns'].include?(:permissions) && !VueScaffold::NON_PERMISSIBLES.include?(model.name) && model.reflect_on_association(:permissions) && config['list']['permissions'] != false # the gem's permissions (not scaffold :private's own rules)
          # show action
          config['show'] ||= {}
          config['show']['columns'] = ([ :id ] + config['list']['columns']) unless config['show'].key?('columns')
          config['show']['groups'] ||= []
          config['show']['groups'].each do |group|
            group['label'] = I18n.t(group['label'].to_s) if group['label'].is_a?(Symbol)
          end
          # search action
          config['search'] ||= {}
          config['search']['optional_columns'] ||= []
          # the search a list opens with (not nested): { column: { operator:, value1: } }
          config['search']['defaults'] = config['search']['defaults'].to_h { |col, v| [ col.to_s, v.to_h.transform_keys(&:to_s).transform_values(&:to_s) ] } if config['search']['defaults'].present?
          unless config['search']['columns'].is_a?(Array)
            config['search']['columns'] = []
            config['list']['columns'].each do |col|
              config['search']['columns'] << col if (config['columns'].key?(col.to_s) && config['columns'][col.to_s].key?('search_sql')) || model.respond_to?("vs_search_#{col}")
            end
          end
          unless config['search']['text'].is_a?(Array)
            config['search']['text'] = []
            config['list']['columns'].each do |col|
              config['search']['text'] << col if config['columns'].key?(col.to_s) && config['columns'][col.to_s].key?('search_sql') && [:string, :text].include?(config['columns'][col.to_s]['type'])
            end
          end
          # files are searched by having one or not, never as text
          file_columns = config['columns'].filter_map { |col, data| col if data['form_ui'].to_s == 'file' }
          config['search']['text'] = config['search']['text'].reject { |c| file_columns.include?(c.to_s) } if config['search']['text'].is_a?(Array)
          # merging with configurations from the model's scaffold features
          config = self.vs_config_merge(config) rescue config
          config['create']['columns'] = config['create']['columns'].map(&:to_s).uniq
          config['update']['columns'] = config['update']['columns'].map(&:to_s).uniq
          config['list']['columns'] = config['list']['columns'].map(&:to_s).uniq
          config['show']['columns'] = config['show']['columns'].map(&:to_s).uniq
          # list columns hidden until a person chooses for themselves (list:
          # { hidden: [ :ipv6 ] }): their hidden columns while they've saved
          # none (Handler::Preferences); still in the Columns menu to tick on
          if config['list'].key?('hidden')
            hidden = Array(config['list']['hidden']).map(&:to_s).uniq
            unknown = hidden - config['list']['columns']
            raise ArgumentError, "#{model.name} list hidden: not list columns: #{unknown.join(', ')}" if unknown.any?
            raise ArgumentError, "#{model.name} list hidden: every list column (one always stays)" if hidden.size >= config['list']['columns'].size
            config['list']['hidden'] = hidden
          end
          # setup virtual columns information & translations of symbols for labels/select options/descriptions
          ['create', 'update', 'list', 'show'].each do |k|
            config[k]['columns'].each do |c|
              config['columns'][c] ||= {}
            end
          end
          # a search column the model searches itself (vs_search_<column>):
          # a column of its own, labeled, though listed nowhere else
          (config['search']['columns'] + config['search']['optional_columns']).each do |c|
            config['columns'][c.to_s] ||= {} if model.respond_to?("vs_search_#{c}")
          end
          # (an association's keys are shown by its own column; a plain column
          # named *_id, a tenant_id or client_id, is labeled like any other)
          association_keys = model.reflect_on_all_associations(:belongs_to).map { |assoc| assoc.foreign_key.to_s }
          config['columns'].each do |col, col_params|
            col_params['label'] ||= model.human_attribute_name(col) unless col == 'lock_version' || association_keys.include?(col)
            col_params['list_label'] = I18n.t(col_params['list_label'].to_s) if col_params['list_label'].is_a?(Symbol) # (the list's header only)
            col_params['label'] = I18n.t(col_params['label'].to_s) if col_params['label'].is_a?(Symbol)
            col_params['description'] = I18n.t(col_params['description'].to_s, default: [ "descriptions.#{model.model_name.i18n_key}.#{col_params['description']}".to_sym ]) if col_params['description'].is_a?(Symbol)
            col_params['options'] ||= {}
            col_params['ui'] ||= col_params['form_ui']
            col_params['css_class'] ||= 'vs-center' if col_params['ui'].to_s == 'checkbox'
            col_params['css_class'] ||= 'vs-datetime' if %w[date datetime time].include?(col_params['ui'].to_s) # narrow, centred
            col_params['options']['placeholder'] ||= I18n.t("#{model.model_name.i18n_key}.#{col}", scope: [ :placeholders ], default: '') if [:string, :text].include?(col_params['type'])
            if col_params['options'].key?('select')
              col_params['options']['select'].each do |k,v|
                col_params['options']['select'][k] = I18n.t(v.to_s, default: [ "selects.#{model.model_name.i18n_key}.#{col}.#{v}".to_sym ] ) if v.is_a?(Symbol)
              end
            end
            col_params['options']['array'] = true if col_params['array']
            next if model.columns_hash.key?(col) || col_params.key?('association')
            col_params['type'] = :virtual
            col_params['sortable'] = col_params.key?('sort_sql') unless col_params.key?('sortable')
            col_params['form_ui'] ||= :string
            col_params['ui'] ||= :string
          end
          # setup search
          config['search']['columns'] = config['search']['columns'].map(&:to_s)
          config['search']['optional_columns'] = config['search']['optional_columns'].map(&:to_s)
          config['search']['text'] = config['search']['text'].map(&:to_s)
          config['search']['joins'] ||= {}
          # setup CRUD actions
          config['actions'] ||= {}
          config['actions']['create'] = {
            'enabled' => config['actions']['create'] != false,
            'type' => 'collection',
            'permission' => 'create',
            'method' => 'GET',
            'url' => model.vs_collection_path('new'),
            'icon' => 'fa-plus',
            'label' => I18n.t('scaffold.actions.create'),
            'order' => 100
          }.merge(config['actions']['create'] || {})

          config['actions']['list'] = {
            'enabled' => config['actions']['list'] != false,
            'type' => 'collection',
            'permission' => 'read',
            'method' => 'GET',
            'url' => model.vs_collection_path,
            'icon' => 'fa-sync',
            'label' => I18n.t('scaffold.actions.list'),
            'order' => 200
          }.merge(config['actions']['list'] || {})

          config['actions']['update'] = {
            'enabled' => config['actions']['update'] != false,
            'batch' => ((config['batch']['update'] != false) rescue true),
            'type' => 'member',
            'permission' => 'update',
            'method' => 'GET',
            'batch_form' => true, # on marked rows: open the batch form (other batch actions send the marks)
            'url' => model.vs_member_path('edit'),
            'icon' => 'fa-edit',
            'icon_batch' => 'fa-pen',
            'label' => I18n.t('scaffold.actions.update'),
            'order' => 100
          }.merge(config['actions']['update'] || {})

          config['actions']['delete'] = {
            'enabled' => config['actions']['delete'] != false,
            'batch' => ((config['batch']['delete'] != false) rescue true),
            'confirm' => true,
            'type' => 'member',
            'permission' => 'delete',
            'method' => 'DELETE',
            'url' => model.vs_member_path,
            'icon' => 'fa-trash',
            'icon_batch' => 'fa-trash-alt',
            'label' => I18n.t('scaffold.actions.delete'),
            'order' => 200
          }.merge(config['actions']['delete'] || {})

          config['actions']['show'] = {
            'enabled' => config['actions']['show'] != false,
            'type' => 'member',
            'permission' => 'read',
            'method' => 'GET',
            'url' => model.vs_member_path,
            'icon' => 'fa-eye',
            'label' => I18n.t('scaffold.actions.show'),
            'order' => 300
          }.merge(config['actions']['show'] || {})
          config['actions']['mark'] = { 'enabled' => config['actions']['mark'] != false }

          # export and import (backup and restore) for Serializable models
          if model.vs_serializable?
            {
              'serialize' => { 'type' => 'member', 'batch' => true, 'download' => true, 'background' => true, 'icon' => 'fa-file-export', 'icon_batch' => 'fa-file-export', 'label' => I18n.t('serialization.export'), 'order' => 900 },
              'serialize_all' => { 'type' => 'collection', 'download' => true, 'background' => true, 'icon' => 'fa-file-export', 'label' => I18n.t('serialization.export_all'), 'order' => 900 },
              'deserialize' => { 'type' => 'collection', 'upload' => true, 'icon' => 'fa-file-import', 'label' => I18n.t('serialization.import_new'), 'order' => 910 },
              'deserialize_overwrite' => { 'type' => 'collection', 'upload' => true, 'icon' => 'fa-file-import', 'label' => I18n.t('serialization.import_overwrite'), 'order' => 911 }
            }.each do |name, defaults|
              if config['actions'][name] == false
                config['actions'].delete(name)
              else
                permission = name.start_with?('deserialize') ? 'deserialize' : 'serialize'
                config['actions'][name] = defaults.merge('permission' => permission).merge(config['actions'][name] || {})
              end
            end
          end

          # the list as a spreadsheet (list: { csv: true }, or the columns it
          # may hold: csv: [ :address, :name ]; Handler::CsvDownload): as it
          # stands, for whoever reads the list (read, always: its entry's label,
          # icon or order may change, not that)
          config['list']['csv'] = config['list']['csv'].map(&:to_s) if config['list']['csv'].is_a?(Array)
          if config['list']['csv'].present? && config['actions']['download_csv'] != false
            config['actions']['download_csv'] = { 'type' => 'collection', 'download' => true, 'list_state' => true, 'icon' => 'fa-file-csv',
                                                  'label' => I18n.t('scaffold.actions.download_csv'), 'order' => 890 }
                                                .merge(config['actions']['download_csv'] || {}).merge('permission' => 'read')
          else
            config['actions'].delete('download_csv')
          end

          # a spreadsheet uploaded into the list (list: { csv_upload: { columns:,
          # key: } }; Handler::CsvUpload): the columns a file may set, and the
          # column(s) finding an existing row. Never for the platform's models
          # (NON_PERMISSIBLES: rules of their own a spreadsheet would bypass).
          # No permission of its own: upload_csv_authorized_for?
          upload = config['list']['csv_upload']
          if upload.is_a?(Hash) && config['actions']['upload_csv'] != false && !VueScaffold::NON_PERMISSIBLES.include?(model.name)
            upload = upload.stringify_keys
            config['list']['csv_upload'] = { 'columns' => Array(upload['columns']).map(&:to_s), 'key' => Array(upload['key']).map(&:to_s) }
            config['actions']['upload_csv'] = { 'type' => 'collection', 'upload' => true, 'csv_upload' => true, 'icon' => 'fa-file-csv',
                                                'label' => I18n.t('scaffold.actions.upload_csv'), 'order' => 891 }
                                              .merge(config['actions']['upload_csv'] || {}).except('permission')
          else
            config['list'].delete('csv_upload')
            config['actions'].delete('upload_csv')
          end

          # setup batch columns if enabled
          if config['actions']['update']['batch']
            config['batch'] ||= {}
            unless config['batch'].key?('columns')
              cols = []
              config['update']['columns'].each do |col|
                cols << col unless config['columns'][col]['unique'] || config['columns'][col].key?('association') || %w[file json].include?(config['columns'][col]['form_ui'].to_s)
              end
              config['batch']['columns'] = cols
            end
            config['batch']['columns'] = config['batch']['columns'].map(&:to_s)
          end
          config['actions'].each do |action, action_params|
            action_params['confirm_text'] = I18n.t(action_params['confirm_text'].to_s) if action_params['confirm_text'].is_a?(Symbol)
            action_params['label'] = I18n.t(action_params['label'].to_s, default: [ "scaffold.actions.#{action_params['label']}".to_sym ]) if action_params['label'].is_a?(Symbol)
            action_params['type'] = action_params['type'].to_s
            action_params['enabled'] = true unless action_params.key?('enabled')
            next if VueScaffold::Model::CRUD_ACTIONS.include?(action) || action_params['client']
            # custom actions: served by ScaffoldActions#action_<name> at the model's
            # member path (member types) or collection path; the verb does not
            # matter (only panels use it, to tell a form's GET from its submit)
            member = action_params['member'] == true || action_params['type'] == 'member'
            action_params['url'] ||= member ? model.vs_member_path(action) : model.vs_collection_path(action)
          end
          # setup default sorting by updated_at
          config['sorting'] = { 'updated_at' => :desc } if !config.key?('sorting') && model.columns_hash.key?('updated_at')
          config
        end
      end
    end

    # The default list ends with Notes, then the record's history together:
    # its audits, who last updated it and when (updated_by, updated_at), in
    # that order (the recycle bin adds Deleted at after them). Users reorder
    # lists as they like (Columns).
    TRAILING_LIST_COLUMNS = %w[notes audits updated_by updated_at].freeze

    def self.trailing_order(columns)
      trailing = TRAILING_LIST_COLUMNS.filter_map { |name| columns.find { |col| col.to_s == name } }
      columns.reject { |col| TRAILING_LIST_COLUMNS.include?(col.to_s) } + trailing
    end

    # scaffold :commenting: a Notes column (the count of notes; it opens them
    # nested under the row, where New adds one with the "comment"
    # permission). Leave it out with list: { notes: false }.
    def self.commenting_config_merge(config)
      config['list']['columns'] = config['list']['columns'] + [ :notes ] unless config['list']['notes'] == false || config['list']['columns'].any? { |col| col.to_s == 'notes' }
      config['columns']['notes']['css_class'] = 'vs-center'
      config['columns']['notes']['label'] = I18n.t('scaffold.texts.notes')
      config['columns']['notes']['search_sql'] = 'comments.text'
      config
    end

    # Recycle bin (formerly the Auditing controller concern), for `scaffold :auditing`.
    module Recyclable
      def self.vs_config_merge(config)
        list_audit_columns = [ :audits, :updated_by, :updated_at ]
        show_audit_columns = [ :audits, :created_at, :updated_at, :updated_by ]
        listed = config['list']['columns'].map(&:to_s)
        config['list']['columns'] = config['list']['columns'] + list_audit_columns.reject { |col| listed.include?(col.to_s) } # (where the config puts them, if it does)
        config['show']['columns'] = config['show']['columns'] - show_audit_columns + show_audit_columns
        config['create']['columns'] = config['create']['columns'] - list_audit_columns
        config['update']['columns'] = config['update']['columns'] - list_audit_columns
        config['columns']['updated_at']['css_class'] ||= 'vs-datetime' # (a model's own kept: a fitted list's vs-tight)
        config['columns']['updated_by'] = { 'css_class' => 'vs-center' }.merge(config['columns']['updated_by'] || {})
        config['search']['columns'] = config['search']['columns'] - ['updated_at'] + ['updated_at']
        config['recycle'] = {}
        config
      end

      def recycle_list_authorized_for?(user, record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (record || self).respond_to?(:authorized_for?)
        (record || self).authorized_for?(user, 'recycle', options)
      end

      def recycle_expunge_authorized_for?(user, record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (record || self).respond_to?(:authorized_for?)
        (record || self).authorized_for?(user, 'expunge', options)
      end

      def recycle_expunge_all_authorized_for?(user, record = nil, options = {})
        recycle_expunge_authorized_for?(user, record, options)
      end

      def recycle_recover_authorized_for?(user, record = nil, options = {})
        return VueScaffold.admin_user?(user) if vs_unruled? # no rules: fail closed
        return true unless (record || self).respond_to?(:authorized_for?)
        (record || self).authorized_for?(user, 'recover', options)
      end

      def recycle_show_authorized_for?(user, record = nil, options = {})
        recycle_list_authorized_for?(user, record, options)
      end
    end
  end
end
