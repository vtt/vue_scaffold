require 'vue_scaffold/handler/recycling'
require 'vue_scaffold/handler/serialization'
require 'vue_scaffold/handler/preferences'
require 'vue_scaffold/handler/csv_download'
require 'vue_scaffold/handler/csv_upload'

module VueScaffold
  # Transport-independent scaffold request handling: list/search/sort/paging,
  # show, forms, create/update/destroy (single and batch) and the recycle bin.
  #
  # An adapter (the HTTP controller concern now, the ActionCable channel later)
  # builds an engine per request from a context and calls #prepare then
  # #perform; the engine returns a Result instead of rendering.
  #
  # Per-model behavior comes from the model (see VueScaffold::Model): configuration,
  # `<action>_authorized_for?`, and the ScaffoldColumns / ScaffoldActions
  # modules, which are mixed into the engine so their methods share its state
  # (@user, @record, @config, @count_maps, @records, ...).
  class Handler
    include Rails.application.routes.url_helpers
    include Recycling
    include Serialization
    include Preferences
    include CsvDownload
    include CsvUpload

    Result = Struct.new(:status, :json, keyword_init: true)

    attr_reader :model, :action, :params, :session, :path, :verb, :user, :current_user,
                :config, :record, :json, :status, :result,
                :nesting, :nesting_parent_id, :nesting_parent_model, :nesting_parent_record,
                :nesting_parent_association, :nesting_parent_inverse_association,
                :nesting_parent_inverse_association_column

    # params:  ActionController::Parameters for the call
    # session: hash-like per-session store (page size, preferences, simulated user)
    # path:    request path the client uses to refresh forms
    # verb:    'GET', 'POST', 'PUT', 'DELETE' (custom actions may serve a form and its submit)
    def initialize(model:, action:, params:, session:, path:, verb:, user:, current_user:)
      @model = model
      @action = action.to_s
      @params = params
      @session = session
      @path = path
      @verb = verb.to_s.upcase
      @user = user
      @current_user = current_user
      @json = {}
      @status = nil
      @result = nil
      extend VueScaffold::Columns
      use_model_columns(@model)
      model_modules(@model, :ScaffoldActions).each { |m| extend m }
    end

    # Makes a model's column values available, e.g. when an action renders
    # another model's record (audit details).
    def use_model_columns(model)
      model_modules(model, :ScaffoldColumns).each { |m| extend m }
    end

    # ScaffoldColumns / ScaffoldActions defined by the model class or by its
    # included concerns (e.g. VueScaffold::Models::User), most generic first so
    # the class's own definitions win.
    def self.model_modules(model, name)
      model.ancestors.take_while { |a| a != ActiveRecord::Base }
           .select { |a| a.const_defined?(name, false) }
           .map { |a| a.const_get(name, false) }
           .reverse
    end

    def model_modules(model, name) = self.class.model_modules(model, name)

    def default_url_options = { locale: I18n.locale }

    # Request action name, for column code written against controller helpers.
    def action_name = @action

    # Loads the record, parses nesting and authorizes the action. Returns a
    # Result when the call must stop here, nil otherwise.
    def prepare
      @config = @model.vs_normalized_config.deep_dup
      if params[:id] && params[:id].to_s != '0' && !@action.include?('recycle_')
        # a download reads its file in pieces later: the record without its files
        @record = @action == 'attachment' && @verb == 'GET' ? VueScaffold::Attachments.find_without_files(@model, params[:id]) : @model.find_by(id: params[:id])
        return halt(:not_found) unless @record
      end
      decode_batch_marks
      vs_action = VueScaffold::Model.vs_action(@action)
      @json['_execjs_'] = @config[vs_action]['execjs'] if @config[vs_action].try(:key?, 'execjs')
      # checking for nesting parameters
      @nesting = JSON.parse(params['_nesting_']) rescue nil
      if @nesting.is_a?(Hash)
        @nesting_parent_id = @nesting['parent_id']
        return halt(:bad_request) unless @nesting_parent_id.is_a?(String) || @nesting_parent_id.is_a?(Integer) # (one id: not a list, nor an object)
        @nesting_parent_model = @nesting['parent'].to_s.safe_constantize
        return halt(:bad_request) unless @nesting_parent_model.is_a?(Class) && @nesting_parent_model < ActiveRecord::Base
        @nesting_parent_record = @nesting_parent_model.find_by(id: @nesting_parent_id)
        return halt(:bad_request) unless @nesting_parent_record
        @nesting_parent_association = @nesting_parent_model.reflections[@nesting['association'].to_s]
        return halt(:bad_request) unless @nesting_parent_association
        # a list of this screen's model, under a parent the user may read
        # (else any association of any record could be listed or exported here)
        listed = (@nesting_parent_association.klass rescue nil)
        return halt(:bad_request) unless listed && (listed <= @model || @model <= listed)
        return unauthorized if @nesting_parent_record.respond_to?(:authorized_for?) && !@nesting_parent_record.authorized_for?(@user, 'read')
        @nesting_parent_inverse_association = @nesting_parent_association.inverse_of
        @nesting_parent_inverse_association_column = @nesting_parent_inverse_association.name.to_s if @nesting_parent_inverse_association
      end
      if @model.respond_to?("#{vs_action}_authorized_for?", true)
        # NOTE: @nested_parent_record is never set (long-standing typo for
        # @nesting_parent_record), so create is authorized at model level here;
        # the model's authorization checks the parent when the record is saved.
        return unauthorized unless @model.send("#{vs_action}_authorized_for?", @user, vs_action == 'create' ? @nested_parent_record : @record, { nesting: @nesting, nesting_parent: @nesting_parent_record })
      elsif VueScaffold::Paths.ruleless_action?(@model, @action) && !VueScaffold.admin_user?(@user)
        return unauthorized # a custom action naming no rule: site admins only (nothing implied)
      end
      nil
    end

    # Runs a scaffold action (index, show, new, create, edit, update, destroy,
    # recycle_*) or a model custom action (ScaffoldActions#action_<name>).
    def perform(name)
      method = "action_#{name}"
      raise ArgumentError, "unknown scaffold action #{name} for #{@model.name}" unless respond_to?(method, true)
      # a write the user may not make, anywhere in the action (a custom
      # action, a hook): everything it wrote is rolled back, and it is refused
      permission = @model.vs_action_permission("#{VueScaffold::Model.vs_action(@action)}_authorized_for?") if @model.respond_to?(:vs_action_permission)
      VueScaffold::WriteGuard.with_action_permission(@model, permission) do
        # (joinable: after_commit callbacks wait for the real commit; an action
        # that rolls back part of its work uses transaction(requires_new: true))
        ActiveRecord::Base.transaction(requires_new: true) { send(method) }
      end
      @result || respond(@json, :ok)
    rescue VueScaffold::WriteRefused => e
      write_refused(e)
      @json = {}
      unauthorized
    end

    # Marked rows (`_batch_`) arrive as objects in a body, but as JSON strings
    # in a query (GET), like _nesting_; actions always see objects.
    def decode_batch_marks
      marks = params['_batch_']
      return unless marks.is_a?(Array) && marks.any?(String)
      params['_batch_'] = marks.map { |m| m.is_a?(String) ? (JSON.parse(m) rescue m) : m }
    end

    def respond(json, status = :ok)
      @result = Result.new(status: status, json: json)
    end

    def halt(status)
      @result = Result.new(status: status, json: nil)
    end

    # Refused: 403 when signed in but not allowed (the client shows a message),
    # 401 when nobody is signed in (the client opens the login dialog).
    def unauthorized
      respond(@json, refusal_status)
    end

    def refusal_status
      @user ? :forbidden : :unauthorized
    end

    # list
    def action_index
      return @result unless list_query(paginate: true)
      # the files stay in the database: their sizes come instead
      @query = VueScaffold::Attachments.list_select(@query, @model, VueScaffold::Attachments.columns(@model).keys)
      @records = @query.to_a
      @query_ids = @records.map(&:id)
      list_preload(@records)
      items = []
      @records.each do |record|
        item = get_list_column_values(record)
        # check authorization for member actions
        actions = {}
        batchable = false
        @list_config['actions'].each do |k,v|
          next if !v || k == 'mark' || (v['member'] != true && v['type'] != 'member')
          if @model.respond_to?("#{k}_authorized_for?", true)
            actions[k] = v['enabled'] == false ? false : @model.send("#{k}_authorized_for?", @user, record, { constraints: @query_ids, nesting: @nesting })
          else
            actions[k] = true
          end
          batchable = true if actions[k] && v['batch']
        end
        item['_actions_'] = actions
        item['_label_'] = record.to_label
        item['_lock_version_'] = record.try(:lock_version)
        item['_highlight_'] = false
        item['_mark_'] = false if batchable
        item['_scaffold_'] = nil
        item['_panel_'] = nil
        item['_deleted_'] = false
        item['_modified_'] = false
        items << item
      end
      if params.key?('id')  # update row
        @json.merge!({ item: items.first, '_id_': @record.id })
      elsif params.key?('_select_') # ajax select
        @json['items'] = items
      else
        @status = I18n.t('scaffold.status.listing', label: VueScaffold.human_model_name(@model, count: @count).downcase, start: @pagination_start, stop: @pagination_stop, total: count_text)
        @json.merge!({
          '_scaffold_': {
            config: @list_config,
            items: items,
            nesting: @nesting,
            pagination: @pagination,
            preferences: scaffold_preferences,
            searching: @searching,
            sorting: @sorting
          }
        })
      end
      respond(@json, :ok)
    end

    # The list's query (@query), as the list has it: its scope, the user's
    # rule, one row (@record), or the rows under the nesting's parent row,
    # searched (@searching) and sorted (@sorting); a page of it (paginate),
    # or all of it (Download CSV). False when refused (@result set).
    def list_query(paginate:)
      if @model.respond_to?(:vs_list_scope)
        takes_user = @model.method(:vs_list_scope).parameters.any? { |type, name| name == :user || type == :keyrest } # (an app's own, older: without it)
        @query ||= takes_user ? @model.vs_list_scope(nesting: @nesting, params: params, user: @user) : @model.vs_list_scope(nesting: @nesting, params: params)
      end
      @query ||= @model.unscoped
      filter_list_config
      if @model.respond_to?(:authorized_query)
        @query = @query.merge(@model.authorized_query(@user))
        if VueScaffold.denied_query?(@query)
          halt(refusal_status)
          return false
        end
      end
      if @record
        @query = @query.where(id: @record.id)
      else
        # the parent row's children, as a list of ids: merged in, the
        # association's condition would replace a rule's on the same column
        # (Identity's user_id = the user, by user_id = the parent row's id)
        if @nesting_parent_association
          children = @nesting_parent_record.send(@nesting_parent_association.name).unscope(:order, :select, :includes, :preload, :eager_load)
          @query = @query.where(@model.primary_key => children.select(@model.arel_table[@model.primary_key]))
          # through rows in between (a group's users, through its memberships):
          # only those the user may read lead to a child, or the list would
          # tell of rows they may not see (a disabled membership)
          if (through = readable_through_ids)
            @query = @query.where(@model.primary_key => through)
          end
        end
        # includes associations from config
        @query = @query.includes(@config['includes']) if @config.key?('includes')
        # includes all non-polymorphic belongs_to associations for eager loading
        @query = @query.includes(@model.reflect_on_all_associations(:belongs_to).map { |assoc| assoc.name.to_s if @config['list']['columns'].include?(assoc.name.to_s) && assoc.options[:class_name] != @model.name && !assoc.options.key?(:polymorphic) }.compact)
        # checking for search parameters
        @searching = JSON.parse(params['_searching_']) rescue {}
        @searching = {} unless @searching.is_a?(Hash)
        @searching['columns'] = {} unless @searching['columns'].is_a?(Hash)
        @searching['text'] = '' unless @searching['text'].is_a?(String)
        # a list opened afresh (no search sent, not nested): its default search
        # (config search defaults), shown in the search form, changed or
        # cleared there like any other
        if !params.key?('_searching_') && @nesting.blank? && @list_config['search']['defaults'].present?
          @searching['columns'] = @list_config['search']['defaults'].transform_values { |v| { 'value1' => '', 'value2' => '', 'unit' => 'MB' }.merge(v) }
        end
        # a select or checkbox column is searched by Equals or Not equals (all
        # its form offers): eq, or none (a menu entry's or dashboard's
        # shorthand, mine=yes; a default written so), as Equals, so the form
        # shows it (it showed a blank operator; found by the vpn app)
        @searching['columns'].each do |k, v|
          next unless v.is_a?(Hash) && %w[select checkbox].include?(@config.dig('columns', k, 'search_ui').to_s)
          v['operator'] = 'equals' if v['operator'].blank? || v['operator'] == 'eq'
        end
        # search conditions go into a subquery of record ids, so joins (to
        # has-many associations too) never repeat a record in the list
        searched = @model.unscoped
        searching = false
        if @searching['columns'].count > 0
          # process advanced search options
          @searching['columns'].each do |k,v|
            next unless v.is_a?(Hash)
            next if !@list_config['search']['columns'].try(:include?, k) && !@list_config['search']['optional_columns'].try(:include?, k)
            next if (v['value1'].to_s.length == 0 && !['is_null', 'is_not_null'].include?(v['operator'])) || !@config['columns'].key?(k)
            if (hook = search_hook(k)) # (the model's own search of it: no search_sql needed)
              next unless column_readable?(k)
              searched = @model.public_send(hook, searched, v.slice('operator', 'value1', 'value2', 'unit'), user: @user)
              searching = true
              next
            end
            next if @config['columns'][k]['search_sql'].blank? && @config['columns'][k]['search_ui'].to_s != 'count' # (a count: none needed)
            next unless column_readable?(k) # (a hidden column: never searched, it would reveal its values)
            if (counted = children_count_condition(searched, k, v))
              searched = counted
              searching = true
              next
            end
            next if @config['columns'][k]['search_sql'].blank? # (a count-only column's text operators: nothing to match)
            if (exists = children_search_condition(searched, k, v))
              searched = exists
              searching = true
              next
            end
            searched = search_joins(searched, k)
            enum = @model.defined_enums[k] if @model.respond_to?(:defined_enums)
            v = v.merge('value1' => enum[v['value1']].to_s) if enum&.key?(v['value1'].to_s) # an enum's key: the value stored
            searched = typed_search_condition(searched, k, v) || search_condition(searched, search_sql_for(k), v, @config['columns'][k]['search_ui'].to_s)
            searching = true
          end
        end
        if @searching['text'].length > 0
          # process text search (outer joins: a record whose association is
          # empty still matches on its other columns)
          search_text_sql = []
          @config['search']['text'].each do |col|
            next unless @config['columns'].key?(col) && @config['columns'][col]['search_sql'].present? && column_readable?(col)
            searched = search_joins(searched, col)
            search_text_sql << search_sql_for(col)
          end
          pattern = "%#{ActiveRecord::Base.sanitize_sql_like(@searching['text'])}%"
          if search_text_sql.count > 0
            searched = searched.where("concat(#{search_text_sql.join(",'#{@config['search']['delimiter'] || ' '}',")}) ILIKE ?", pattern)
            searching = true
          end
        end
        if searching
          key = "#{@model.quoted_table_name}.#{@model.connection.quote_column_name(@model.primary_key)}"
          @query = @query.where("#{key} IN (#{searched.select(Arel.sql(key)).to_sql})")
        end
        # query should be constrained by search and authorization from here
        # get count before applying sorting
        VueScaffold.debug "sql = #{@query.to_sql}"
        if paginate
          requested = (JSON.parse(params['_pagination_']) rescue {})
          requested = {} unless requested.is_a?(Hash)
          @count, @count_estimated = list_count(@query, requested['page'].to_s.to_i, list_page_size(requested['size']))
        end
        # checking for user sort parameters
        @sorting = JSON.parse(params['_sorting_']) rescue {}
        @sorting = {} unless @sorting.is_a?(Hash)
        user_sorting = []
        if @sorting['_order_'].is_a?(Array)
          @sorting['_order_'].each do |col|
            next unless @config['columns'].key?(col) && @config['columns'][col]['sortable'] && column_readable?(col) # (sorting by a hidden column would reveal its order)
            direction = @sorting[col] == 'sort-down' ? 'asc' : 'desc'
            if @config['columns'].key?(col) && @config['columns'][col].key?('sort_sql')
              user_sorting << Arel.sql("#{association_guarded_sql(col, @config['columns'][col]['sort_sql'])} #{direction}")
              @query = @query.references(sort_sql_tables(@config['columns'][col]['sort_sql'])) # (the eager-loaded tables it names: joined, as Rails does for a plain order)
            elsif @model.columns_hash.key?(col)  # database column sorting
              user_sorting << { col => direction }
            elsif @config['columns'][col].key?('association') && @config['columns'][col]['association']['multiple'] # has_many association sorting
              (count = readable_count_sql(col)) && user_sorting << Arel.sql("#{count} #{direction}")
            end
          end
          @query = @query.reorder(user_sorting + sort_tie_breakers) if user_sorting.count > 0
        end
        # check for default sort parameters
        if user_sorting.count == 0 && @config['sorting'].is_a?(Hash) && @config['sorting'].count > 0
          config_sorting = []
          @sorting['_order_'] ||= []
          @config['sorting'].each do |k,v|
            next if !@config['columns'].key?(k) || !@config['columns'][k]['sortable']
            if @config['columns'].key?(k) && @config['columns'][k].key?('sort_sql')
              config_sorting << Arel.sql("(#{association_guarded_sql(k, @config['columns'][k]['sort_sql'])}) #{v}")
              @query = @query.references(sort_sql_tables(@config['columns'][k]['sort_sql'])) # (the eager-loaded tables it names: joined, as Rails does for a plain order)
            elsif @model.columns_hash.key?(k)  # database column sorting
              config_sorting << { k => v }
            elsif @config['columns'][k].key?('association') && @config['columns'][k]['association']['multiple'] # has_many association sorting
              (count = readable_count_sql(k)) && config_sorting << Arel.sql("#{count} #{v}")
            end
            if v.to_s.downcase == 'asc'
              @sorting[k] = 'sort-down'
            elsif v.to_s.downcase == 'desc'
              @sorting[k] = 'sort-up'
            end
            @sorting['_order_'] << k
          end
          @sorting['_default_'] = true
          @query = @query.reorder(config_sorting + sort_tie_breakers) if config_sorting.length > 0
        end
        list_paginate if paginate
      end
      true
    end

    # a page of the list: the one asked for (_pagination_), in the size asked
    # (remembered), else the user's
    def list_paginate
      @pagination = JSON.parse(params['_pagination_']).slice('page', 'size') rescue {}
      @pagination = {} unless @pagination.is_a?(Hash)
      pagination_size = @pagination['size'].to_s.to_i
      session['page_size'] = pagination_size if pagination_size > 0 && pagination_size <= 100
      pagination_size = (@user.try(:data).try(:[], 'preferences').try(:[], 'page_size') || session['page_size']  || 25).to_i if pagination_size <= 0 || pagination_size > 100
      pagination_page = @pagination['page'].to_s.to_i
      pagination_page = @count if pagination_page < 0
      if pagination_page * pagination_size >= @count
        page = @count / pagination_size
        page = page + 1 unless @count % pagination_size == 0
        pagination_page = page
      end
      pagination_page = 1 if pagination_page == 0
      @pagination_start = ((pagination_page - 1) * pagination_size) + 1
      @pagination_start = @count if @pagination_start > @count
      @pagination_stop = ((pagination_page - 1) * pagination_size ) + pagination_size
      @pagination_stop = @count if @pagination_stop > @count
      @pagination['page'] = pagination_page
      @pagination['size'] = pagination_size
      @pagination['total'] = @count
      @pagination['estimated'] = true if @count_estimated # (at least that many: the last page unknown)
      @pagination['text'] = I18n.t('scaffold.view.pagination')
      @query = @query.offset((pagination_page - 1) * pagination_size).limit(pagination_size)
    end

    def action_show
      return halt(:not_found) unless @record
      return unauthorized if @record.respond_to?(:authorized_for?) && !@record.authorized_for?(@user, 'read')
      @status = I18n.t('scaffold.status.showing', label: @model.model_name.human.downcase)
      @json['_panel_'] = { 'nesting': !!params['_id_'], id: params['_id_'] || @record.id, components: get_show_components, groups: @config['show']['groups'], label: "#{I18n.t('scaffold.actions.show')} (#{@model.model_name.human})" }
      respond(@json, :ok)
    end

    # A file column's file, over HTTP (AttachmentsController): GET the file
    # (the record's read permission and the column's), POST/PUT a new one
    # (multipart "file", or { filename, data } in base64), DELETE it (the
    # record's update permission and the column's). An optional lock_version
    # guards against changes in between (409).
    def action_attachment
      col = params['column'].to_s
      return halt(:not_found) unless @record && VueScaffold::Attachments.column?(@model, col) && !@model.vs_secret_columns.include?(col)
      return attachment_change(col) unless @verb == 'GET'
      # as the record's Properties: the model's rules (public, admins only
      # without rules), the record's, the column's (the model's and the record's)
      return halt(:not_found) unless attachment_reachable?(col, %w[list show create update])
      return unauthorized unless @model.show_authorized_for?(@user, @record, { nesting: @nesting })
      return unauthorized unless attachment_column_allowed?(col, 'read')
      file = VueScaffold::Attachments.download(@record, col)
      return halt(:not_found) unless file
      respond({ '_attachment_' => file }, :ok)
    end

    def attachment_change(col)
      # as an edit: a column of the update form (or options http: true), the
      # model's, the record's and the column's rules
      return halt(:not_found) unless attachment_reachable?(col, %w[update])
      return unauthorized unless @model.update_authorized_for?(@user, @record, { nesting: @nesting })
      return unauthorized unless attachment_column_allowed?(col, 'update')
      upload = @verb == 'DELETE' ? :remove : VueScaffold::Attachments.upload(params['file'], max: VueScaffold::Attachments.max_size(@model, col))
      upload = :missing if upload == :keep || (upload == :remove && @verb != 'DELETE') # an upload without a file
      return format_refused(nil) if format_errors({}, { col => upload }).any?
      if params['lock_version'].present? && @record.respond_to?(:lock_version) && @record.lock_version != params['lock_version'].to_i
        return respond({ 'lock_version' => @record.lock_version, 'errors' => { col => [ I18n.t('scaffold.errors.files.changed') ] } }, :conflict)
      end
      VueScaffold::Attachments.assign(@record, col, upload)
      if safe_save(@record)
        respond({ 'column' => col, 'file' => VueScaffold::Attachments.info(@record, col), 'lock_version' => @record.try(:lock_version) }.compact, :ok)
      else
        respond({ 'errors' => @record.errors }, :not_acceptable)
      end
    rescue ActiveRecord::StaleObjectError
      respond({ 'lock_version' => @record.reload.lock_version, 'errors' => { col => [ I18n.t('scaffold.errors.files.changed') ] } }, :conflict)
    end

    # A file column the HTTP endpoint serves: one these screens show (for a
    # change, the update form), or declared for it with options http: true
    # (a file only the app's own pages or programs handle)
    def attachment_reachable?(col, screens)
      return true if @config.dig('columns', col, 'options', 'http')
      screens.any? { |k| (@config.dig(k, 'columns') || []).map(&:to_s).include?(col) }
    end

    def attachment_column_allowed?(col, permission)
      return true unless @model.respond_to?(:authorized_column_for?)
      @model.authorized_column_for?(@user, permission, col) && (!@record.respond_to?(:authorized_column_for?) || @record.authorized_column_for?(@user, permission, col))
    end

    def action_new
      return unauthorized if @model.respond_to?(:authorized_for?) && !@model.authorized_for?(@user, 'create')
      record = @model.new
      create_button = { label: I18n.t('scaffold.buttons.create'), method: 'POST', url: @model.vs_collection_path, primary: true }
      if @nesting_parent_inverse_association_column
        # the parent, and the nesting (authorization may depend on the parent row)
        create_button['params'] = { @nesting_parent_inverse_association.foreign_key => @nesting_parent_id, '_nesting_' => params['_nesting_'] }
        if @nesting_parent_inverse_association.foreign_type
          create_button['params'][@nesting_parent_inverse_association.foreign_type] = @nesting_parent_model.name
          record[@nesting_parent_inverse_association.foreign_type] = @nesting_parent_model.name
          record[@nesting_parent_inverse_association.foreign_key] = @nesting_parent_id
        end
      end
      cancel_button = { label: I18n.t('scaffold.buttons.cancel'), cancel: true }
      buttons = [ create_button, cancel_button ]
      opt = {}
      refresh_values('create').each do |k, v|
        record.send("#{k}=", v['value']) if v.key?('value')
        (opt[:offset] ||= {})[k.to_s] = v['offset'] if v.key?('offset')
        (opt[:search] ||= {})[k.to_s] = v['search'] if v.key?('search')
      end
      @status = I18n.t('scaffold.status.creating', label: @model.model_name.human.downcase)
      @json['_panel_'] = { id: nil, model: @model.name, path: @path, refresh_params: form_refresh_params, buttons: buttons, components: get_form_components(record, 'create', opt), label: "#{I18n.t('scaffold.actions.create')} (#{@model.model_name.human})", groups: @config['create']['groups'] }
      respond(@json, :ok)
    end

    def action_create
      return unauthorized if @model.respond_to?(:authorized_for?) && !@model.authorized_for?(@user, 'create')
      authorized_params = form_fields('create') & params.keys
      uploads = file_uploads(authorized_params)
      documents = json_documents(authorized_params)
      authorized_params = permitted_params(authorized_params - uploads.keys - documents.keys)
      return format_refused(authorized_params) if format_errors(authorized_params, uploads, creating: true).any?
      record = @model.new(authorized_params)
      uploads.each { |col, upload| VueScaffold::Attachments.assign(record, col, upload) }
      documents.each { |col, document| record[col] = document }
      return unauthorized if record.respond_to?(:authorized_for?) && !record.authorized_for?(@user, 'create')
      return foreign_keys_refused(record) if foreign_keys_refused?(record)
      saved = safe_save(record)
      return unauthorized if @write_refused
      if saved
        @status = I18n.t('scaffold.status.created', label: "#{@model.model_name.human.downcase} '#{record.to_label}'")
        save_notice(record)
        @json['_refresh_'] = true
        respond(@json, :created)
      else
        @json['errors'] = record.errors
        respond(@json, :not_acceptable)
      end
    end

    def action_edit
      if @record
        return unauthorized if @record.respond_to?(:authorized_for?) && !@record.authorized_for?(@user, 'update')
        buttons = [
          { label: I18n.t('scaffold.buttons.update'), method: 'PUT', url: @model.vs_member_path(id: @record.id), primary: true },
          { label: I18n.t('scaffold.buttons.cancel'), cancel: true }
        ]
        opt = {}
        refresh_values('update').each do |k, v|
          @record.send("#{k}=", v['value']) if v.key?('value')
          (opt[:search] ||= {})[k.to_s] = v['search'] if v.key?('search')
          (opt[:offset] ||= {})[k.to_s] = v['offset'] if v.key?('offset')
        end
        components = get_form_components(@record, 'update', opt)
        @status = I18n.t('scaffold.status.editting', label: "#{@model.model_name.human.downcase} '#{@record.to_label}'")
        @json['_panel_'] = { id: @record.id, model: @model.name, path: @path, refresh_params: form_refresh_params, buttons: buttons, label: "#{I18n.t('scaffold.actions.update')} (#{@model.model_name.human})", components: components, groups: @config['update']['groups'] }
        @json['_panel_']['lock_version'] = @record.lock_version if @record.respond_to?('lock_version')
      elsif params['_batch_']
        buttons = [
          { label: I18n.t('scaffold.buttons.update'), method: 'PUT', url: @model.vs_member_path(id: 0), primary: true },
          { label: I18n.t('scaffold.buttons.cancel'), cancel: true }
        ]
        refreshed = refresh_values('batch')
        @batch_values = refreshed.to_h { |k, v| [ k, v['value'] ] }
        batch_search = refreshed.select { |_, v| v.key?('search') }.to_h { |k, v| [ k.to_s, v['search'] ] }
        batch_offset = refreshed.select { |_, v| v.key?('offset') }.to_h { |k, v| [ k.to_s, v['offset'] ] }
        @status = "#{I18n.t('scaffold.batch.label')}: #{I18n.t('scaffold.status.editting', label: @model.model_name.human.downcase)}"
        @json['_panel_'] = { id: nil, model: @model.name, path: @path, refresh_params: form_refresh_params, buttons: buttons, label: "#{I18n.t('scaffold.actions.update')} (#{@model.model_name.human}) - #{I18n.t('scaffold.batch.label')}", components: get_form_components(nil, 'update', batch: true, search: batch_search, offset: batch_offset), groups: @config['update']['groups'], batch: true }
      end
      respond(@json, :ok)
    end

    def action_update
      authorized_params = []
      if @record
        # pre-change authorization check
        return unauthorized if @record.respond_to?(:authorized_for?) && !@record.authorized_for?(@user, 'update')
        authorized_params << 'lock_version' if @record.respond_to?(:lock_version)
        authorized_params += form_fields('update') & params.keys
        uploads = file_uploads(authorized_params)
        documents = json_documents(authorized_params)
        update_data = permitted_params(authorized_params - uploads.keys - documents.keys)
        return format_refused(update_data) if format_errors(update_data, uploads).any?
        begin
          @record.assign_attributes(update_data)
          uploads.each { |col, upload| VueScaffold::Attachments.assign(@record, col, upload) }
          documents.each { |col, document| @record[col] = document }
          # post-change authorization check
          return unauthorized if @record.respond_to?(:authorized_for?) && !@record.authorized_for?(@user, 'update')
          return foreign_keys_refused(@record) if foreign_keys_refused?(@record)
              saved = safe_save(@record)
          return unauthorized if @write_refused
          if saved
            @status = I18n.t('scaffold.status.updated', label: "#{@model.model_name.human.downcase} '#{@record.to_label}'")
            save_notice(@record)
            updated_attributes = get_list_column_values(@record)
            updated_attributes['_lock_version_'] = @record.lock_version if @record.respond_to?('lock_version')
            updated_attributes['_label_'] = @record.to_label
            @json['_id_'] = @record.id
            @json['item'] = updated_attributes
            respond(@json, :ok)
          else
            @json['errors'] = @record.errors
            respond(@json, :not_acceptable)
          end
        rescue ActiveRecord::StaleObjectError
          @record.reload
          @json['conflicts'] = @record.attributes.slice(*update_data.keys)
          respond(@json, :conflict)
        end
      elsif params['_batch_'].is_a?(Array) # batch update
        authorized_params = form_fields('batch') & params.keys
        batch_update_data = permitted_params(authorized_params)
        return format_refused(batch_update_data) if format_errors(batch_update_data).any?
        errors = []
        count = 0
        params['_batch_'].each do |hash|
          # authorization first, on the row as stored, then anything else: a
          # row the user can't read is "not found" (named by the label sent,
          # never its own), one they can't change "not allowed"
          record = @model.find_by(id: hash['id'])
          if record.nil? || !batch_readable?(record)
            errors << I18n.t('scaffold.texts.skip_error', label: hash['label'], reason: I18n.t('scaffold.errors.not_found'))
          elsif record.respond_to?(:authorized_for?) && !record.authorized_for?(@user, 'update')
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: I18n.t('scaffold.errors.unauthorized'))
          elsif record.try(:lock_version) != hash['lock_version']
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: I18n.t('scaffold.errors.stale_record'))
          elsif (record.assign_attributes(batch_update_data) || true) && record.respond_to?(:authorized_for?) && !record.authorized_for?(@user, 'update') # (and as it will be)
            errors << I18n.t('scaffold.texts.skip_error', label: hash['label'], reason: I18n.t('scaffold.errors.unauthorized'))
          elsif foreign_keys_refused?(record)
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: record.errors.full_messages.to_sentence)
          elsif safe_save(record)
            count = count + 1
          elsif @write_refused # a row the user may not write: skipped, the others go on
            @write_refused = false
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: I18n.t('scaffold.errors.unauthorized'))
          else
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: record.errors.full_messages.to_sentence.presence || I18n.t('scaffold.errors.update'))
          end
        end
        @status = "#{I18n.t('scaffold.batch.label')} (#{count}): #{I18n.t('scaffold.status.updated', label: VueScaffold.human_model_name(@model, count: count).downcase)}"
        @json['_refresh_'] = true
        @json['_unmark_'] = true
        @json['_message_'] = { css_class: 'is-warning', label: I18n.t('scaffold.errors.batch_update'), text: errors.map { |e| ERB::Util.h(e) }.join('<br>') } if errors.count > 0
        respond(@json, :ok)
      else
        halt(:not_found)
      end
    end

    def action_destroy
      if @record
        return unauthorized if @record.respond_to?(:authorized_for?) && !@record.authorized_for?(@user, 'delete')
        if @record.try(:lock_version) != params['lock_version']
          @json['_message_'] = { css_class: 'is-danger', label: I18n.t('scaffold.errors.delete'), text: ERB::Util.h("#{I18n.t('scaffold.errors.stale_record')}: #{@record.to_label}") }
        elsif safe_destroy(@record)
          @json['_refresh_'] = true
          @status = I18n.t('scaffold.status.deleted', label: "#{@model.model_name.human.downcase} '#{@record.to_label}'")
        elsif @write_refused
          return unauthorized
        else
          @json['_message_'] = { css_class: 'is-danger', label: I18n.t('scaffold.errors.delete'), text: ERB::Util.h([ @record.to_label, @record.errors.full_messages.to_sentence.presence ].compact.join(': ')) }
        end
        respond(@json, :ok)
      elsif params['_batch_'].is_a?(Array) # batch destroy
        errors = []
        count = 0
        params['_batch_'].each do |hash|
          # authorization first (as for a batch update), then the version
          record = @model.find_by(id: hash['id'])
          if record.nil? || !batch_readable?(record)
            errors << I18n.t('scaffold.texts.skip_error', label: hash['label'], reason: I18n.t('scaffold.errors.not_found'))
          elsif record.respond_to?(:authorized_for?) && !record.authorized_for?(@user, 'delete')
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: I18n.t('scaffold.errors.unauthorized'))
          elsif record.try(:lock_version) != hash['lock_version']
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: I18n.t('scaffold.errors.stale_record'))
          elsif safe_destroy(record)
            count = count + 1
          elsif @write_refused
            @write_refused = false
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: I18n.t('scaffold.errors.unauthorized'))
          else
            errors << I18n.t('scaffold.texts.skip_error', label: record.to_label, reason: record.errors.full_messages.to_sentence.presence || I18n.t('scaffold.errors.delete'))
          end
        end
        @status = "#{I18n.t('scaffold.batch.label')} (#{count}): #{I18n.t('scaffold.status.deleted', label: VueScaffold.human_model_name(@model, count: count).downcase)}"
        @json['_message_'] = { css_class: 'is-warning', label: I18n.t('scaffold.errors.batch_delete'), text: errors.map { |e| ERB::Util.h(e) }.join('<br>') } if errors.count > 0
        @json['_refresh_'] = true
        @json['_unmark_'] = true
        respond(@json, :ok)
      else
        halt(:not_found)
      end
    end

    # a batch row the user may read (else it is answered as not found)
    def batch_readable?(record)
      return true if VueScaffold.admin_user?(@user)
      return false if VueScaffold.unruled_model?(record.class)
      !record.respond_to?(:authorized_for?) || record.authorized_for?(@user, 'read')
    end

    def filter_list_config
      @list_config = @config.deep_dup
      ['batch', 'create', 'update', 'show', 'sorting'].each { |k| @list_config.delete(k) }
      @list_config['list'].delete('csv') # (Download CSV's columns: the server's)
      @list_config['list'].delete('csv_upload') # (Upload CSV's columns and key: the server's too)
      # the parent's column, left out of a nested list (also when it has no rows yet)
      inverse = @nesting_parent_inverse_association_column
      @list_config['columns'][inverse]['association']['model'] ||= @nesting_parent_model.name if inverse && @list_config.dig('columns', inverse, 'association')
      @list_config['columns'].each do |col, data|
        if @list_config['list']['columns'].include?(col) || @list_config['search']['columns'].include?(col) || @list_config['search']['optional_columns'].include?(col)
          data.delete('type')
          data.delete('form_ui')
          data.delete('unique')
          data.delete('match')
          data.delete('search_sql')
          data.delete('sort_sql')
          data.delete('count_conditions')
        else
          @list_config['columns'].delete(col)
        end
        @list_config['search'].delete('joins')
        @list_config['search'].delete('delimiter')
      end
      if @list_config.key?('recycle') && @model.respond_to?(:recycle_list_authorized_for?)
        if @model.recycle_list_authorized_for?(@user)
          @list_config['recycle']['empty'] = !recycled_audits('recycle').exists? # (the user's own bin: what it would list)
        else
          @list_config.delete('recycle')
        end
      end
      # remove unauthorized columns: from the list, the search (it could
      # reveal their values) and the config sent
      (@config['list']['columns'] | @config['search']['columns'].to_a | @config['search']['optional_columns'].to_a | @config['search']['text'].to_a).each do |col|
        next if column_readable?(col)
        @list_config['list']['columns'].delete(col)
        @list_config['search']['columns']&.delete(col)
        @list_config['search']['optional_columns']&.delete(col)
        @list_config['search']['text']&.delete(col)
        @list_config['columns'].delete(col)
      end
      if notes_hidden? # no comment permission on this model: no Notes column
        @list_config['list']['columns'].delete('notes')
        %w[columns optional_columns text].each { |k| @list_config['search'][k]&.delete('notes') }
        @list_config['columns'].delete('notes')
      end
      markable = false
      # remove unauthorized actions
      @config['actions'].each do |action, v|
        if v.is_a?(Hash) && v['menu'] == false # (an action called by the app's own code: no menu entry)
          @list_config['actions'].delete(action)
          next
        end
        if VueScaffold::Paths.ruleless_action?(@model, action) # (no rule: site admins only)
          @list_config['actions'].delete(action) unless VueScaffold.admin_user?(@user)
          next
        end
        next if action == 'mark' || !@model.respond_to?("#{action}_authorized_for?", true)
        if @model.send("#{action}_authorized_for?", @user, nil, { nesting: @nesting, nesting_parent: @nesting_parent_record })
          markable = true if v['enabled'] && v['batch']
        else
          @list_config['actions'].delete(action)
        end
      end
      @list_config['actions']['mark']['enabled'] = markable if @list_config['actions']['mark']['enabled']
      @list_config
    end

    def get_list_column_values(record)
      @list_config ||= filter_list_config
      # get count maps
      @count_maps ||= begin
        map = {}
        @model.reflect_on_all_associations(:has_many).each do |assoc|
          next if !@list_config['list']['columns'].include?(assoc.name.to_s)
          counted = counted_children(@model.unscoped.where(id: @query_ids || record.id), assoc, assoc.name, rule: true)
          map[assoc.name.to_s] = counted.group(:id).count(:id)
        end
        map
      end
      item = { id: record.id }
      @list_config['list']['columns'].each do |col|
        if col == @nesting_parent_inverse_association_column
          @list_config['columns'][col]['association']['model'] ||= @nesting_parent_model.name
          next
        end
        if respond_to?("#{@model.model_name.singular}_#{col}_column")  # model column value
          item[col] = send("#{@model.model_name.singular}_#{col}_column", record, @config['columns'][col])
        elsif respond_to?("#{col}_column")  # shared column value
          item[col] = send("#{col}_column", record, @config['columns'][col])
        elsif @config['columns'][col]['form_ui'].to_s == 'file'
          item[col] = { 'style' => nil, 'value' => VueScaffold::Attachments.info(record, col) }
        elsif @config['columns'][col].key?('association')
          if @config['columns'][col]['association']['multiple']
            value = @count_maps[col][record.id] || 0
            link = @config['columns'][col]['association']['model'].safe_constantize.try(:authorized_for?, @user, value > 0 ? 'read' : 'create')
            item[col] = { 'style' => nil, 'value' => value, 'link' => link }
          else
            assoc_record = record.send(col)
            # its name only to whoever may read it (asked once for the page's records)
            readable = association_readable?(assoc_record, association_page_ids(col))
            if readable && @config['columns'][col]['association']['polymorphic'] # (its screen too: what kind of record it is)
              item['_routes_'] ||= {}
              item['_routes_'][col] = assoc_record.class.vs_collection_path
            end
            item[col] = { 'style' => nil, 'value' => (assoc_record.to_label if readable), id: (assoc_record.id if readable), link: (true if readable && assoc_record.respond_to?(:authorized_for?)) }
          end
        else
          item[col] = { 'style' => nil, 'value' => VueScaffold::Model.client_value(@model, col, record.send(col)) }
        end
      end
      item
    end

    def get_show_components
      components = []
      @config['show']['columns'].each do |col|
        ui = @config['columns'][col]['ui']
        next if ui.nil? || col == @nesting_parent_inverse_association_column
        next if @record.respond_to?(:authorized_column_for?) && VueScaffold::Model.column_aliases(@model, col).any? { |name| !@record.authorized_column_for?(@user, 'read', name) }
        next unless column_readable?(col)
        next if col == 'permissions' && !@user.try(:admin?) && !%w[VueScaffold::Group VueScaffold::User].include?(@model.name)
        next if col == 'notes' && notes_hidden?
        options = @config['columns'][col]['options'] || {}
        options['readonly'] = true
        if respond_to?("#{@model.model_name.singular}_#{col}_show_column")  # model column show value
          ui = 'string'
          value = send("#{@model.model_name.singular}_#{col}_show_column", @record, @config['columns'][col])
        elsif respond_to?("#{col}_show_column")  # shared column show value
          ui = 'string'
          value = send("#{col}_show_column", @record, @config['columns'][col])
        elsif respond_to?("#{@model.model_name.singular}_#{col}_column")  # model column value
          ui = 'string'
          helper_result = send("#{@model.model_name.singular}_#{col}_column", @record, @config['columns'][col])
          value = (helper_result['value'] || helper_result[:value]) rescue nil
        elsif respond_to?("#{col}_column")  # shared column value
          ui = 'string'
          helper_result = send("#{col}_column", @record, @config['columns'][col])
          value = (helper_result['value'] || helper_result[:value]) rescue nil
        elsif @config['columns'][col].key?('association')
          if @config['columns'][col]['association']['multiple']
            relation = @record.send(col)
            klass = relation.try(:klass)
            # only the records the user may read
            if klass && !@user.try(:admin?)
              relation = relation.none if VueScaffold.unruled_model?(klass) # admins only
              relation = relation.where(klass.primary_key => klass.authorized_query(@user, 'read').unscope(:order).select(klass.primary_key)) if klass.respond_to?(:authorized_query)
            end
            conditions = count_conditions(col)
            relation = relation.where(conditions) if klass && conditions
            value = relation.try(:count)
          else
            associated = @record.send(col)
            value = (associated.to_label if association_readable?(associated))
          end
        elsif @config['columns'][col]['form_ui'].to_s == 'file'
          ui = 'file'
          value = VueScaffold::Attachments.info(@record, col)
        elsif ui.to_s == 'select'
          ui = 'string'
          value = options.key?('select') ? options['select'][@record[col].to_s] : @record.send(col)
        else
          value = VueScaffold::Model.client_value(@model, col, @record.send(col))
        end
        components << { 'column' => col, 'label' => @config['columns'][col]['label'], 'value' => value, 'ui' => ui, 'options' => options }
      end
      components
    end

    # The columns a create or update form shows, and its save takes: the
    # model's vs_form_columns(action, columns, record:, nesting:) when it has
    # one (e.g. another name of a record, made or edited in its parent's
    # nested list: its name alone), else its config's
    def action_columns(action, record)
      columns = @config.dig(action, 'columns') || []
      return columns unless %w[create update].include?(action.to_s) && @model.respond_to?(:vs_form_columns)
      Array(@model.vs_form_columns(action.to_s, columns.map(&:to_s), record: record, nesting: @nesting)).map(&:to_s)
    end

    def get_form_components(record, action, opt = {})
      components = []
      columns = action_columns(action, record)
      columns = (@config['batch']['columns'] rescue []) if opt[:batch]
      only = form_only
      columns.each do |col|
        next if only && !only.include?(col) # (a refresh of some fields: those alone)
        next if @model.respond_to?(:authorized_column_for?) && (@model.columns_hash.key?(col) || VueScaffold::Model.column_aliases(@model, col).size > 1) &&
                VueScaffold::Model.column_aliases(@model, col).any? { |name| !@model.authorized_column_for?(@user, action, name) || (record && !record.authorized_column_for?(@user, action, name)) } # (an association: its foreign key's rule too)
        ui = @config['columns'][col]['form_ui']
        next if ui.nil? || col == @nesting_parent_inverse_association_column
        options = @config['columns'][col]['options'] || {}
        options['description'] = @config['columns'][col]['description']
        options['required'] = @config['columns'][col]['required']
        options['error'] = nil
        options['input'] = false
        if respond_to?("#{@model.model_name.singular}_#{col}_form_column")  # model column form value
          form_data = send("#{@model.model_name.singular}_#{col}_form_column", record, @config['columns'][col].merge(opt))
          ui = form_data['ui']
          value = form_data['value']
          options.merge!(form_data['options']) if form_data.key?('options')
        elsif respond_to?("#{col}_form_column")  # shared column form value
          form_data = send("#{col}_form_column", record, @config['columns'][col].merge(opt))
          ui = form_data['ui']
          value = form_data['value']
          options.merge!(form_data['options']) if form_data.key?('options')
        elsif @config['columns'][col].key?('association')
          next if @config['columns'][col]['association']['multiple']
          assoc = @model.reflections[col]
          options['column'] = assoc.foreign_key
          if @config['columns'][col]['association']['polymorphic']
            poly_column = @model.reflections[col].foreign_type
            poly_type = record ? record[poly_column] : @batch_values&.dig(poly_column)
            # offered: the models declaring this association (has_many or
            # has_one as: it) and scaffolded (an app's internal ones, with
            # no screen of their own, never), and the type a saved record
            # has whatever it is (kept, not emptied; never one a form sends)
            saved_type = record&.persisted? ? record.attribute_in_database(poly_column) : nil
            declared = VueScaffold::Paths.polymorphic_parents(@model, col).select { |m| m.respond_to?(:vs_config) && (m.table_exists? rescue false) }
            offered = declared.map(&:name)
            offered << saved_type if saved_type && !offered.include?(saved_type)
            label = ->(name) { (klass = name.safe_constantize) ? VueScaffold.human_model_name(klass) : name }
            poly_options = {
              required: options['required'] || !@model.columns_hash[poly_column].null,
              error: nil,
              input: false,
              column: poly_column,
              dependencies: [ col ] + Array(options['dependencies']).map(&:to_s), # (what follows the record follows its type too)
              select: offered.map { |m| [ m, label.(m) ] }.sort_by { |_, l| l.to_s.downcase }
            }
            # only a type the form offers; its records only where the user
            # may list them (admins: all; others, visitors included: by the
            # model's rules, none for a model with no rules)
            select_model = poly_type.safe_constantize if poly_type && offered.include?(poly_type)
            if select_model && !VueScaffold.admin_user?(@user)
              select_model = nil if VueScaffold.unruled_model?(select_model) || !select_model.respond_to?(:authorized_query)
            end
            components << { 'batched' => opt[:batch] ? '' : nil, 'column' => poly_column, 'label' => @model.human_attribute_name(poly_column) || poly_column.humanize, 'value' => poly_type, 'ui' => 'select', 'options' => poly_options, 'validated' => true }
            if select_model
              if select_model.respond_to?(:to_label)
                value = record ? record[options['column']] : @batch_values&.dig(options['column'])
                options.merge!(select_labelled(select_model, value: value, search: select_search(opt, options['column']), offset: select_offset(opt, options['column'])))
              else
                select_query = select_model.respond_to?(:authorized_query) ? select_model.authorized_query(@user) : select_model.unscoped
                value = record ? record[options['column']] : @batch_values&.dig(options['column'])
                options.merge!(select_records(select_model, select_query.unscope(:order), value: value, search: select_search(opt, options['column']), offset: select_offset(opt, options['column'])))
              end
            else
              options['select'] = []
            end
            options['is_loading'] = false
            options['required'] = true if options['polymorphic_type_required'] && poly_type
          else # normal association
            select_model = assoc.klass
            # a model with no rules: site admins only (as association_readable?)
            select_model = nil if select_model && VueScaffold.unruled_model?(select_model) && !VueScaffold.admin_user?(@user)
            if select_model
              select_query = select_model.respond_to?(:authorized_query) ? select_model.authorized_query(@user) : select_model.unscoped
              select_query = select_model.vs_select_scope(select_query) if select_model.respond_to?(:vs_select_scope) # (records the model never offers)
              value = record ? (record[options['column']] rescue nil) : @batch_values&.dig(options['column'])
              options.merge!(select_records(select_model, select_query, value: value, search: select_search(opt, options['column']), offset: select_offset(opt, options['column']), key: (assoc.options[:primary_key] || select_model.primary_key).to_s))
            else
              options['select'] = {}
            end
          end
          value = record[options['column']] rescue nil
        elsif ui.to_s == 'file'
          value = (VueScaffold::Attachments.info(record, col) if record) # never the file itself
        else
          value = VueScaffold::Model.client_value(@model, col, (record.send(col) rescue nil))
        end
        if opt[:batch]
          options['batch'] = true
          value = @model.columns_hash[col].default rescue nil
        end
        components << { 'batched' => opt[:batch] ? '' : nil, 'column' => col, 'label' => @config['columns'][col]['label'], 'value' => value, 'ui' => ui, 'options' => options, 'validated' => true }
      end
      components
    end

    private

    # Values with a format of their own (a column's options: format inet,
    # cidr, macaddr or uuid, from its type; url, color, tel): column =>
    # [message] for those that don't fit. Rails would drop a bad IP or UUID
    # (nil) or the database refuse it; this says why instead.
    FORMAT_CHECKS = {
      'inet' => ->(v, _o) { (IPAddr.new(v) rescue nil).present? },
      'cidr' => ->(v, _o) { ip = (IPAddr.new(v) rescue nil); ip.present? && ip.to_s == (IPAddr.new(v.split('/').first) rescue nil).to_s }, # no host bits
      'macaddr' => ->(v, _o) { v.match?(/\A\h{2}([:-]?\h{2}){5}\z|\A\h{4}\.\h{4}\.\h{4}\z/) },
      'uuid' => ->(v, _o) { v.match?(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/) },
      'url' => ->(v, _o) { uri = (URI.parse(v) rescue nil); uri.is_a?(URI::HTTP) && uri.host.present? },
      'color' => ->(v, _o) { v.match?(/\A#\h{6}\z/) },
      'tel' => ->(v, _o) { v.match?(/\A\+?[\d\s().\/-]{3,}\z/) },
      # bit(n): exactly n 0s and 1s; bit varying(n): at most n
      'bit' => ->(v, o) { v.match?(/\A[01]+\z/) && (o['bit_length'].nil? || v.length == o['bit_length'].to_i) },
      'bit_varying' => ->(v, o) { v.match?(/\A[01]+\z/) && (o['bit_length'].nil? || v.length <= o['bit_length'].to_i) }
    }.freeze

    # Values the database would refuse, or the column's options do not take:
    # column => [message]. Formats, lengths (varchar(n), maxlength), number
    # limits (minimum, maximum: decimal(p,s), integer types), an enum's
    # choices; an array's items each; ranges (permitted_params).
    def format_errors(values, uploads = {}, creating: false)
      @format_errors = (@value_errors || {}).dup
      values.to_h.each do |col, value|
        next if @format_errors.key?(col.to_s)
        options = @config.dig('columns', col.to_s, 'options') || {}
        next if options['range_of'] # (checked as it was read: permitted_params)
        numeric = %i[integer bigint decimal float].include?(@model.columns_hash[col.to_s]&.type)
        message = Array(value.is_a?(Array) ? value : [ value ]).lazy.filter_map { |item| item_error(options, item, numeric: numeric) }.first
        @format_errors[col.to_s] = [ message ] if message
      end
      # files: too large, of a type not accepted, or missing where required
      uploads.each do |col, upload|
        message = VueScaffold::Attachments.refusal(@model, col, upload)
        message ||= I18n.t('errors.messages.blank') if @config.dig('columns', col, 'required') && (upload == :remove || (creating && upload == :keep))
        @format_errors[col] = [ message ] if message
      end
      @format_errors
    end

    # A number written to be huge ("1e3000000000"): parsed at once, but
    # formatting it (to save it) would build a string of that many digits
    def huge_number?(text) = text.length > 100 || text.match?(/e\s*[+-]?\d{4,}/i)

    def item_error(options, item, numeric: false)
      return nil if item.nil? || item.is_a?(Hash) || item.is_a?(Array)
      text = item.to_s.strip
      return nil if text.empty?
      return I18n.t('scaffold.errors.limits.not_a_number') if numeric && huge_number?(text)
      format = options['format'] || %w[url color tel].find { |f| options[f] }
      if format && FORMAT_CHECKS.key?(format) && !FORMAT_CHECKS[format].call(text, options)
        key = format == 'bit_varying' && options['bit_length'].nil? ? 'bits' : format
        return I18n.t("scaffold.errors.formats.#{key}", length: options['bit_length'])
      end
      return I18n.t('scaffold.errors.limits.too_long', count: options['maxlength']) if options['maxlength'] && text.length > options['maxlength'].to_i
      if options['strict_select'] && options['select'].respond_to?(:key?) && !options['select'].key?(text)
        return I18n.t('scaffold.errors.limits.not_a_choice')
      end
      if (options['minimum'] || options['maximum']) && !options['strict_select']
        number = (BigDecimal(text) rescue nil)
        return I18n.t('scaffold.errors.limits.not_a_number') if number.nil? && !%w[string select].include?(options['array_of'].to_s)
        if number
          return I18n.t('scaffold.errors.limits.too_small', minimum: number_text(options['minimum'])) if options['minimum'] && number < BigDecimal(options['minimum'].to_s)
          return I18n.t('scaffold.errors.limits.too_large', maximum: number_text(options['maximum'])) if options['maximum'] && number > BigDecimal(options['maximum'].to_s)
        end
      end
      nil
    end

    def number_text(value)
      number = BigDecimal(value.to_s)
      ActiveSupport::NumberHelper.number_to_delimited(number.frac.zero? ? number.to_i : number.to_s('F'))
    end

    # A range from a form ({ from, to, exclusive }: either end blank for
    # open) as PostgreSQL writes it ("[1,10]"), or the error; a string (an
    # API's "[1,11)") as it is.
    def range_literal(options, value)
      value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
      return [ value.presence, nil ] unless value.is_a?(Hash)
      kind = options['range_of'].to_s
      bounds = value.values_at('from', 'to').map { |b| b.to_s.strip.presence }
      return [ nil, nil ] if bounds.all?(&:nil?)
      return [ nil, I18n.t('scaffold.errors.ranges.not_a_number') ] if %w[integer decimal].include?(kind) && bounds.compact.any? { |b| huge_number?(b) }
      parsed = bounds.map do |b|
        next nil if b.nil?
        case kind
        when 'integer' then Integer(b, 10)
        when 'decimal' then BigDecimal(b)
        when 'date' then Date.iso8601(b)
        else Time.iso8601(b).utc
        end
      rescue ArgumentError, TypeError
        return [ nil, I18n.t("scaffold.errors.ranges.#{kind == 'integer' || kind == 'decimal' ? 'not_a_number' : 'not_a_date'}") ]
      end
      return [ nil, I18n.t('scaffold.errors.ranges.backwards') ] if parsed.all? && parsed[0] > parsed[1]
      if (message = parsed.compact.lazy.filter_map { |b| item_error(options.slice('minimum', 'maximum'), b.is_a?(BigDecimal) ? b.to_s('F') : b.to_s) if %w[integer decimal].include?(kind) }.first)
        return [ nil, message ]
      end
      text = parsed.map do |b|
        case b
        when nil then ''
        when BigDecimal then b.to_s('F')
        when Date then b.iso8601
        when Time then b.iso8601(6)
        else b.to_s
        end
      end
      exclusive = %w[decimal datetime].include?(kind) && ActiveModel::Type::Boolean.new.cast(value['exclusive']) && parsed[1]
      [ "#{parsed[0] ? '[' : '('}#{text[0]},#{text[1]}#{parsed[1] && !exclusive ? ']' : ')'}", nil ]
    end

    # Saves, turning what the database refuses (a unique index, a foreign
    # key, a not-null or check constraint, a value it cannot take) into the
    # record's errors instead of a failure; in a savepoint, so the
    # transaction around it carries on.
    # A form's links (belongs_to) as its selects offer them: each one set or
    # changed must name a record the select would offer this person (one
    # they may read, within the model's vs_select_scope; a polymorphic one's
    # of a type it declares) or a parent that lets them create there (a
    # grant on its descendants), or the save is refused, the link's field
    # marked "not included in the list" (a record that doesn't exist and one
    # they may not see alike). Otherwise a link to a parent they may not see
    # rides along with one they may create under (placement asks that one
    # parent allow it), or a link names a record they could never pick.
    # Links left as they are aren't asked (one that went out of their reach
    # meanwhile stays); the nesting's parent was checked as the list opened;
    # a model-wide create grant places a record under any parent (its links
    # to parents aren't asked; to a user or a group they are); site admins
    # pick anything.
    def foreign_keys_refused?(record)
      return false if VueScaffold.admin_user?(@user)
      anywhere = record.respond_to?(:placement_model_wide_for?) && record.placement_model_wide_for?(@user, 'create') # (a model-wide create: under any parent, one they can't read included)
      @model.reflect_on_all_associations(:belongs_to).each do |assoc|
        key = assoc.foreign_key.to_s
        type = assoc.foreign_type.to_s if assoc.polymorphic?
        next unless record.will_save_change_to_attribute?(key) || (type && record.will_save_change_to_attribute?(type))
        value = record[key]
        next if value.blank?
        next if anywhere && !VueScaffold::NON_PERMISSIBLES.include?(assoc.polymorphic? ? record[type].to_s : assoc.klass.name) && (!type || VueScaffold::Paths.polymorphic_parents(@model, assoc.name).any? { |model| model.name == record[type].to_s }) # (its parents, a declared type's; a link to the platform's records, a user or a group, still as its select offers)
        next if @nesting_parent_record && @nesting_parent_association&.inverse_of&.name == assoc.name && value.to_s == @nesting_parent_record.id.to_s
        declared = !type || VueScaffold::Paths.polymorphic_parents(@model, assoc.name).any? { |model| model.name == record[type].to_s }
        next if declared && selectable?(assoc, record, value)
        next if declared && record.respond_to?(:placement_parent_authorized_for?) && record.placement_parent_authorized_for?(@user, assoc, 'create') # (a parent they may create under, not read: their grant reaches its descendants only)
        record.errors.add(assoc.name, :inclusion)
      end
      record.errors.any?
    end

    def selectable?(assoc, record, value)
      if assoc.polymorphic?
        klass = VueScaffold::Paths.polymorphic_parents(@model, assoc.name).find { |model| model.name == record[assoc.foreign_type].to_s }
        return false unless klass && klass.respond_to?(:authorized_query) && !VueScaffold.unruled_model?(klass)
        query = klass.authorized_query(@user)
        key = klass.primary_key
      else
        klass = assoc.klass
        return false if VueScaffold.unruled_model?(klass)
        query = klass.respond_to?(:authorized_query) ? klass.authorized_query(@user) : klass.unscoped
        query = klass.vs_select_scope(query) if klass.respond_to?(:vs_select_scope)
        key = (assoc.options[:primary_key] || klass.primary_key).to_s
      end
      !VueScaffold.denied_query?(query) && query.where(key => value).exists?
    end

    def foreign_keys_refused(record)
      @json['errors'] = record.errors
      respond(@json, :not_acceptable)
    end

    def safe_save(record)
      saved = false
      record.class.transaction(requires_new: true) { saved = record.save }
      saved
    rescue VueScaffold::WriteRefused => e
      write_refused(e)
    rescue ActiveRecord::StatementInvalid, ActiveModel::RangeError => e
      database_refusal(record, e)
      false
    end

    def safe_destroy(record)
      destroyed = false
      record.class.transaction(requires_new: true) { destroyed = record.destroy }
      destroyed
    rescue VueScaffold::WriteRefused => e
      write_refused(e)
    rescue ActiveRecord::StatementInvalid => e
      database_refusal(record, e)
      false
    end

    # A write the user may not make (VueScaffold::WriteGuard), on this record
    # or any other its save touches: rolled back with the savepoint; the
    # action answers 403 (a batch skips the row).
    def write_refused(error)
      VueScaffold.debug("write refused: #{error.message}")
      @write_refused = true
      false
    end

    def database_refusal(record, error)
      VueScaffold.debug("refused by the database: #{error.class}: #{error.message.lines.first}")
      pg = error.cause
      result = pg.respond_to?(:result) ? pg.result : nil
      field = ->(code) { result&.error_field(code) }
      detail = field.(PG::Result::PG_DIAG_MESSAGE_DETAIL).to_s
      keys = detail[/\AKey \((.+?)\)=/, 1]&.split(', ')&.map { |k| k.delete('"') }
      constraint = field.(PG::Result::PG_DIAG_CONSTRAINT_NAME)
      columns = keys || constraint_columns(record.class, constraint)
      add = ->(cols, message) { (cols.presence || [ :base ]).each { |c| record.errors.add(c.to_sym, message) } }
      case error
      when ActiveRecord::RecordNotUnique then add.(columns, I18n.t('errors.messages.taken'))
      when ActiveRecord::NotNullViolation then add.([ field.(PG::Result::PG_DIAG_COLUMN_NAME) ].compact, I18n.t('errors.messages.blank'))
      when ActiveRecord::InvalidForeignKey
        if (table = detail[/still referenced from table "(.+?)"/, 1])
          add.([], I18n.t('scaffold.errors.constraints.in_use', what: table_label(table)))
        else
          add.(columns, I18n.t('scaffold.errors.constraints.missing'))
        end
      else
        if defined?(PG::CheckViolation) && pg.is_a?(PG::CheckViolation)
          add.(columns, I18n.t('scaffold.errors.constraints.check', name: constraint || field.(PG::Result::PG_DIAG_DATATYPE_NAME)))
        elsif defined?(PG::ExclusionViolation) && pg.is_a?(PG::ExclusionViolation)
          add.(columns, I18n.t('scaffold.errors.constraints.exclusion'))
        else
          # the database's own words only where they are about the data (a
          # value it cannot take, a rule, a trigger's message); never others
          # (a permission, a missing function: the app's, not the user's)
          sqlstate = field.(PG::Result::PG_DIAG_SQLSTATE).to_s
          reason = (field.(PG::Result::PG_DIAG_MESSAGE_PRIMARY) || '').to_s.strip
          message = sqlstate.match?(/\A(22|23|P0001)/) && reason.present? ? I18n.t('scaffold.errors.constraints.refused', reason: reason) : I18n.t('scaffold.errors.constraints.refused_generic')
          add.([ field.(PG::Result::PG_DIAG_COLUMN_NAME) ].compact, message)
        end
      end
    end

    # the columns a constraint of the model's table covers
    def constraint_columns(model, constraint)
      return [] if constraint.blank?
      model.connection.select_values(ActiveRecord::Base.sanitize_sql([ <<~SQL, constraint, model.table_name ]))
        SELECT a.attname FROM pg_constraint c
          JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = ANY (c.conkey)
         WHERE c.conname = ? AND c.conrelid = to_regclass(?)
      SQL
    end

    # what a table holds, in words: its model's name when one is scaffolded
    # The records a refusal says still use this one: their model's name to
    # whoever may list it (site admins: any table), "other records" otherwise
    def table_label(table)
      model = VueScaffold::Paths.registry.values.find { |m| m.table_name.split('.').last == table.split('.').last }
      admin = VueScaffold.admin_user?(@user)
      return VueScaffold.human_model_name(model, count: 2).downcase if model && (admin || (!VueScaffold.unruled_model?(model) && model.respond_to?(:authorized_for?) && model.authorized_for?(@user, 'read')))
      admin && !model ? table.humanize(capitalize: false) : I18n.t('scaffold.errors.constraints.other_records')
    end

    # The JSON columns (form_ui :json) among these parameters, parsed: the
    # editor sends the text (an API may send the value itself); text that
    # is not JSON is an error (format_errors)
    def json_documents(keys)
      @value_errors ||= {}
      keys.map(&:to_s).select { |k| @config.dig('columns', k, 'form_ui').to_s == 'json' }.each_with_object({}) do |k, documents|
        value = params[k]
        value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
        if value.is_a?(String)
          next documents[k] = nil if value.strip.empty?
          value = JSON.parse(value) rescue (next @value_errors[k] = [ I18n.t('scaffold.errors.json') ])
        end
        documents[k] = value
      end
    end

    # The file columns among these parameters, as uploads (VueScaffold::Attachments.upload)
    def file_uploads(keys)
      files = VueScaffold::Attachments.columns(@model)
      keys.map(&:to_s).select { |k| files.key?(k) }.to_h { |k| [ k, VueScaffold::Attachments.upload(params[k], max: files[k]['max_size'].to_i.nonzero?) ] }
    end

    def format_refused(_values)
      @json['errors'] = @format_errors
      respond(@json, :not_acceptable)
    end

    # The values of these columns, permitted. An array column takes a list
    # (the form's list editor); blank items are dropped and a single string
    # is a list of one, so a value never reaches the database as text it
    # would read as an array literal.
    def permitted_params(keys)
      keys = keys.reject { |k| @config.dig('columns', k.to_s, 'generated') } # computed by the database
      # ranges: from a form's { from, to, exclusive } to PostgreSQL's text
      @value_errors ||= {} # (json_documents may have some already)
      keys.each do |k|
        options = @config.dig('columns', k.to_s, 'options') || {}
        next unless options['range_of'] && params.key?(k)
        literal, error = range_literal(options, params[k])
        error ? @value_errors[k.to_s] = [ error ] : params[k] = literal
      end
      arrays, scalars = keys.partition { |k| @model.columns_hash[k.to_s].try(:array) }
      arrays.each do |k|
        value = params[k]
        next if value.nil?
        value = value.strip.empty? ? [] : [ value ] if value.is_a?(String)
        params[k] = Array(value).map { |v| v.is_a?(String) ? v.strip : v }.reject { |v| v.nil? || v == '' }
      end
      params.permit(*scalars, arrays.to_h { |k| [ k, [] ] })
    end

    # The fields a form takes for `action` ('create', 'update', 'batch'), the
    # only request values ever assigned to a record: the form's columns (a
    # belongs_to as its foreign key and type), less those the user may not
    # write and files (uploads). Never another association's writer
    # (group_ids=, memberships=, notes=): those write at once, past every
    # check. The write itself is authorized again when saved (WriteGuard).
    def form_fields(action)
      permission = action == 'create' ? 'create' : 'update'
      collections = @model.reflect_on_all_associations.reject { |a| a.macro == :belongs_to }.flat_map { |a| [ a.name.to_s, "#{a.name.to_s.singularize}_ids" ] }
      maintained = [ @model.primary_key, 'created_at', 'updated_at', 'lock_version', VueScaffold::Auditable::COLUMN ]
      fields = action_columns(action, action == 'update' ? @record : nil).flat_map do |col|
        assoc = @model.reflections[col.to_s]
        next [] if assoc && assoc.macro != :belongs_to
        assoc ? [ assoc.foreign_key.to_s, (assoc.foreign_type.to_s if assoc.foreign_type) ].compact : [ col.to_s ]
      end
      fields.uniq.select do |k|
        next false if collections.include?(k) || maintained.include?(k) || VueScaffold::Attachments.column?(@model, k) && action == 'batch'
        next false unless @model.columns_hash.key?(k) || @model.method_defined?("#{k}=")
        !@model.respond_to?(:authorized_column_for?) || VueScaffold::Model.column_aliases(@model, k).all? { |name| @model.authorized_column_for?(@user, permission, name) } # (a foreign key: its association's rule too)
      end
    end

    # A form refresh's values (`_refresh_`: field => { value: }), only for
    # the form's own fields; files never (a refresh does not carry them).
    # A form's select of records (an association's, a polymorphic one's):
    # { 'select' => [[id, label], ...], 'sorted' => true }, all of them by
    # label, a to z (found by eye), or by the order of the query's own
    # (vs_select_scope). More than config.select_limit: a page of that many,
    # those matching its search box's text (`search`: the model's
    # vs_select_search; none, all, by vs_select_order) from `offset` (its
    # Show more), the current one (`value`) always on the first, with
    # 'remote' (the server searches and pages), 'more' (how many more
    # match), 'next_offset' (where the next page starts) and 'page_size'.
    # Never their files (nor any binary column): a label needs none; the
    # records they link to preloaded.
    def select_records(model, query, value:, search:, offset: 0, key: model.primary_key)
      limit = VueScaffold.config.select_limit.to_i
      own_order = query.order_values.any?
      total = limit.positive? ? query.unscope(:order, :select, :includes, :preload, :eager_load).count : 0
      remote = limit.positive? && (total > limit || search.present? || offset.positive?)
      unless remote
        # by the model's own label order (vs_select_order of its own: the
        # database's, as a searched page's), else by label in Ruby (a to z by eye)
        return { 'select' => select_labels(model, query.reorder(model.vs_select_order, model.arel_table[model.primary_key].asc), key), 'sorted' => true } if !own_order && VueScaffold::Model.own_select_order?(model)
        rows = select_labels(model, query, key)
        return { 'select' => own_order ? rows : rows.sort_by { |_, label| label.to_s.downcase }, 'sorted' => true }
      end
      found = search.present? ? (model.respond_to?(:vs_select_search) ? model.vs_select_search(query, search) : VueScaffold::Model.select_search(model, query, search)) : query
      found = found.reorder(model.respond_to?(:vs_select_order) ? model.vs_select_order : VueScaffold::Model.select_order(model), model.arel_table[model.primary_key].asc) unless own_order
      rows = select_labels(model, found.offset(offset).limit(limit), key) # (in the page's order: a page goes after the last)
      matched = search.present? ? found.unscope(:order, :select, :includes, :preload, :eager_load).count : total
      next_offset = offset + rows.size
      if offset.zero? && value.present? && rows.none? { |id, _| id.to_s == value.to_s }
        rows = select_labels(model, query.unscope(:order).where(key => value).limit(1), key) + rows # (the current one, wherever it is: first)
      end
      { 'select' => rows, 'sorted' => true, 'remote' => true, 'more' => [ matched - next_offset, 0 ].max, 'next_offset' => next_offset, 'page_size' => limit }
    end

    # A polymorphic select's records from a model that labels its own (its
    # class method to_label(user, filter, offset, count): [[id, label], ...],
    # in its order): as select_records, but how many more unknown ('more':
    # true, there are), the model never asked to count them
    def select_labelled(model, value:, search:, offset: 0)
      limit = VueScaffold.config.select_limit.to_i
      return { 'select' => model.to_label(@user), 'sorted' => true } unless limit.positive?
      rows = model.to_label(@user, search, offset.positive? ? offset : nil, limit + 1).to_a
      return { 'select' => rows, 'sorted' => true } if rows.size <= limit && search.nil? && offset.zero?
      more = rows.size > limit
      rows = rows.first(limit)
      next_offset = offset + rows.size
      if offset.zero? && value.present? && rows.none? { |id, _| id.to_s == value.to_s }
        current = (model.respond_to?(:authorized_query) ? model.authorized_query(@user) : model.unscoped).find_by(model.primary_key => value) # (the current one, wherever it is: first)
        rows = [ [ current.id, current.to_label ] ] + rows if current
      end
      { 'select' => rows, 'sorted' => true, 'remote' => true, 'more' => more, 'next_offset' => next_offset, 'page_size' => limit }
    end

    # [[key, label], ...]: their columns but files and binary ones; the
    # records they link to (belongs_to, two levels: a forward's alias's
    # domain) preloaded, those too without them (one query a link, not one a
    # record); a label that needs what was left out (or a link to a model
    # gone): all of it, as it is
    def select_labels(model, query, key)
      lean = query.select_values.empty? ? query.select(select_columns(model, keep: key).map { |column| model.arel_table[column] }) : query
      records = lean.to_a
      select_preload(records, model, 2)
      records.map { |record| [ record[key], record.to_label ] }
    rescue ActiveModel::MissingAttributeError, NameError => e
      raise if e.is_a?(NoMethodError) && !e.is_a?(ActiveModel::MissingAttributeError)
      query.includes(model.reflect_on_all_associations(:belongs_to).reject(&:polymorphic?).map(&:name)).map { |record| [ record[key], record.to_label ] }
    end

    # a model's columns a label may use: all but its files and binary ones
    def select_columns(model, keep: nil)
      skipped = VueScaffold::Attachments.columns(model).keys + model.columns.select { |column| column.type == :binary }.map(&:name)
      model.column_names - (skipped - [ keep.to_s ])
    end

    # the records `records` link to, `depth` levels (a polymorphic link: its
    # own level alone, its records of several kinds)
    def select_preload(records, model, depth)
      return if records.empty? || depth <= 0
      model.reflect_on_all_associations(:belongs_to).each do |link|
        if link.polymorphic?
          ActiveRecord::Associations::Preloader.new(records: records, associations: link.name).call
          next
        end
        parent = link.klass
        keys = [ parent.primary_key, link.options[:primary_key] ].compact.map(&:to_s)
        columns = (select_columns(parent) | keys).map { |column| parent.arel_table[column] }
        ActiveRecord::Associations::Preloader.new(records: records, associations: link.name, scope: parent.unscope(:order).select(columns)).call
        select_preload(records.filter_map { |record| record.association(link.name).target }.uniq, parent, depth - 1)
      end
    end

    # the text a select's search box sent (a refresh with search: its column's)
    def select_search(opt, column)
      search = opt[:search]
      search.is_a?(Hash) ? search[column.to_s].to_s.strip.presence : nil
    end

    # A list's count ("1-25 of N"), [count, estimated]: exact while there
    # are no more than config.list_count_limit rows from the page asked for
    # on (counting stops there: a table of millions counted on every page,
    # sort or search otherwise); more, at least that many (estimated). The
    # last page asked for (page < 1), or a page past the end: counted exactly.
    def list_count(query, page, size)
      cap = VueScaffold.config.list_count_limit.to_i
      return [ query.distinct.count, false ] if cap <= 0 || page < 1
      model = query.model
      key = "#{model.quoted_table_name}.#{model.connection.quote_column_name(model.primary_key)}"
      start = (page - 1) * size
      rows = query.unscope(:select, :order, :includes, :preload, :eager_load, :limit, :offset).select(Arel.sql(key)).distinct.offset(start).limit(cap + 1)
      found = model.connection.select_value("SELECT count(*) FROM (#{rows.to_sql}) vs_counted").to_i
      return [ query.distinct.count, false ] if found.zero? && start.positive? # (past the end: where it ends)
      found > cap ? [ start + cap, true ] : [ start + found, false ]
    end

    # the count as the status line says it (estimated: "10,025+")
    def count_text = @count_estimated ? "#{@count}+" : @count

    # a list's page size: the one asked for (1 to 100), else the user's
    # preference, the session's, 25
    def list_page_size(asked)
      size = asked.to_s.to_i
      return size if size.positive? && size <= 100
      (@user.try(:data).try(:[], 'preferences').try(:[], 'page_size') || session['page_size'] || 25).to_i
    end

    # A list page's linked records (its belongs_to columns), for their cells:
    # polymorphic ones and the model's own (never eager-loaded with the
    # query), and the records their labels name in turn (a group's tenant):
    # one query a link, not one a row. A link to a model gone: left to load
    # as it is.
    def list_preload(records)
      return if records.empty?
      columns = @list_config.dig('list', 'columns') || []
      links = columns.filter_map { |col| (link = @model.reflect_on_association(col.to_s)) && link.macro == :belongs_to ? link : nil }
      links.each do |link|
        ActiveRecord::Associations::Preloader.new(records: records, associations: link.name).call
        records.filter_map { |record| record.association(link.name).target }.uniq.group_by(&:class).each do |klass, linked|
          names = klass.reflect_on_all_associations(:belongs_to).map(&:name)
          ActiveRecord::Associations::Preloader.new(records: linked, associations: names).call if names.any?
        end
      rescue NameError, ActiveRecord::ActiveRecordError => e
        raise if e.is_a?(NoMethodError)
        VueScaffold.debug "list preload of #{link.name}: #{e.class}"
      end
    end

    # where a select's next page starts (its Show more: the offset it sent)
    def select_offset(opt, column)
      offset = opt[:offset]
      offset.is_a?(Hash) ? [ offset[column.to_s].to_i, 0 ].max : 0
    end

    # A refresh of some of a form's fields (a select searched, a field
    # following another): their columns (_only_), nil for all
    def form_only
      return @form_only if defined?(@form_only)
      only = params['_only_']
      only = (JSON.parse(only) rescue nil) if only.is_a?(String)
      @form_only = only.is_a?(Array) ? only.map(&:to_s) : nil
    end

    def refresh_values(action)
      return {} unless params['_refresh_']
      hash = params['_refresh_'].is_a?(String) ? (JSON.parse(params['_refresh_']) rescue {}) : params['_refresh_'].to_unsafe_h rescue {}
      return {} unless hash.is_a?(Hash)
      fields = form_fields(action)
      hash.select { |k, v| fields.include?(k.to_s) && v.is_a?(Hash) && !VueScaffold::Attachments.column?(@model, k) }
    end

    # What a form's field refreshes send back besides the values (a select
    # depending on another field): the nesting it was opened in, which
    # authorization may need (a new note is allowed in a record's notes).
    def form_refresh_params = @nesting ? { '_nesting_' => @nesting } : {}

    # The Notes column (scaffold :commenting) goes with the comment
    # permission: shown to users who may comment somewhere in the model
    # (site admins, a group granted comment, a public model, the model's own
    # rules; on the gem's users, groups, ... whoever may update them), not to
    # everyone who may read its records.
    def notes_hidden?
      return @notes_hidden unless @notes_hidden.nil?
      @notes_hidden = @model.include?(VueScaffold::Commentable) && @model.respond_to?(:authorized_for?) && !@model.authorized_for?(@user, VueScaffold.comment_permission(@model))
    end

    def sort_tie_breakers = @model.vs_sort_tie_breakers

    # joins a search column needs (outer joins, so searching for empty
    # associations works and other matches are not dropped)
    # A column's search expression. Through an association to a model with
    # authorization, the rows of it the user may not read never match, so a
    # search cannot reveal what they hold.
    def search_sql_for(col) = association_guarded_sql(col, @config['columns'][col]['search_sql'])

    # A column's SQL (searching, sorting) through an association: NULL for the
    # associated rows the user may not read (models without rules: for
    # admins only), so neither a match nor an order reveals what they hold.
    def association_guarded_sql(col, sql)
      assoc = @config['columns'][col]['association'] && @model.reflections[col]
      return sql if assoc.nil? || assoc.polymorphic?
      klass = assoc.klass
      return sql if @user.try(:admin?)
      return 'NULL' if VueScaffold.unruled_model?(klass) # admins only
      return sql unless klass.respond_to?(:authorized_query)
      key = "#{klass.quoted_table_name}.#{klass.connection.quote_column_name(klass.primary_key)}"
      "(CASE WHEN #{key} IN (#{klass.authorized_query(@user, 'read').unscope(:order).select(Arel.sql(key)).to_sql}) THEN (#{sql}) END)"
    end

    # the tables a sort expression names ("projects.name"): the guard quotes
    # them, so Rails no longer sees them to join the eager-loaded association
    def sort_sql_tables(sql) = sql.to_s.scan(/(?<![\w."])([a-z_]\w*)\.[a-z_"]/i).flatten.uniq

    # What a to-many column counts of its children (count_conditions: in
    # its column config, { enabled: true }: enabled memberships only): the
    # list, the sort, Properties and the recycle bin count those alone.
    def count_conditions(col)
      conditions = @config.dig('columns', col.to_s, 'count_conditions')
      conditions.is_a?(Hash) && conditions.any? ? conditions : nil
    end

    # For nesting through a has_many :through whose source belongs to the
    # child (Group#users through memberships.user_id): the child ids of the
    # through rows the user may read; nil otherwise (or for site admins)
    def readable_through_ids
      reflection = @nesting_parent_association
      return nil unless reflection.through_reflection? && !@user.try(:admin?)
      source = reflection.source_reflection
      return nil unless source.belongs_to? && !reflection.through_reflection.through_reflection?
      klass = reflection.through_reflection.klass
      rows = @nesting_parent_record.send(reflection.through_reflection.name).unscope(:order, :select, :includes, :preload, :eager_load)
      readable = klass.respond_to?(:authorized_query) ? klass.authorized_query(@user, 'read').unscope(:order) : klass.none
      rows.where(klass.primary_key => readable.select(klass.arel_table[klass.primary_key])).select(klass.arel_table[source.foreign_key])
    end

    # The rows of `parents` joined to their children through assoc, only the
    # children that count (count_conditions) and the user may read (rule):
    # each an id subquery on the child model, on the joined table as Rails
    # names it (a self-join's alias, children_helps: a merged rule would land
    # on the parent's table instead)
    def counted_children(parents, assoc, col, rule: true)
      relation = parents.joins(assoc.name)
      klass = assoc.klass
      connection = klass.connection
      column = "#{connection.quote_table_name(relation.arel.join_sources.last.left.name)}.#{connection.quote_column_name(klass.primary_key)}"
      within = ->(scope) { relation.where(Arel.sql("#{column} IN (#{scope.unscope(:order).select(klass.arel_table[klass.primary_key]).to_sql})")) }
      conditions = count_conditions(col)
      relation = within.call(klass.unscoped.where(conditions)) if conditions
      relation = within.call(klass.authorized_query(@user, 'read')) if rule
      relation
    end

    # Sorting by a to-many column: the count of the children the user may
    # read (the number the list shows), joined in per page row; nil when the
    # user may read none of the model's (models without rules: admins only)
    def readable_count_sql(col)
      assoc = @model.reflections[col]
      return nil unless assoc
      klass = assoc.klass
      return nil unless @user.try(:admin?) || klass.respond_to?(:authorized_query)
      children = counted_children(@model.unscoped, assoc, col, rule: !@user.try(:admin?))
      key = "#{@model.quoted_table_name}.#{@model.connection.quote_column_name(@model.primary_key)}"
      name = @model.connection.quote_table_name("vs_count_#{col}")
      counts = children.unscope(:order, :select).group(Arel.sql(key)).select(Arel.sql("#{key} AS vs_id, COUNT(*) AS vs_count"))
      @query = @query.joins("LEFT JOIN (#{counts.to_sql}) #{name} ON #{name}.vs_id = #{key}")
      "COALESCE(#{name}.vs_count, 0)"
    end

    # Whether the user may read a column of the model (lists, searches, sorting,
    # the recycle bin): a hidden one is never sent, searched or sorted by.
    # Notes need the comment permission (their count too).
    # An association and its foreign key are one column to these rules
    # (VueScaffold::Model.column_aliases): hiding either hides both.
    def column_readable?(col)
      return false if col.to_s == 'notes' && notes_hidden?
      VueScaffold::Model.column_aliases(@model, col).all? { |name| column_name_readable?(name) }
    end

    def column_name_readable?(name)
      return false if VueScaffold.visitor?(@user) && @model.respond_to?(:vs_visitor_hidden_columns) && @model.vs_visitor_hidden_columns.include?(name) # (who made a change: never to visitors)
      !@model.respond_to?(:authorized_column_for?) || @model.authorized_column_for?(@user, 'read', name)
    end

    # Whether the user may see an associated record (its name, a link to it):
    # models without rules, admins only; others by their own rules.
    # constraints: ids of the records asked about together (one query for them)
    def association_readable?(record, constraints = nil)
      return false if record.nil?
      return true if @user.try(:admin?)
      return false if VueScaffold.unruled_model?(record.class) # admins only
      return true unless record.respond_to?(:authorized_for?)
      constraints ? record.authorized_for?(@user, 'read', constraints: constraints) : record.authorized_for?(@user, 'read')
    end

    # The ids a belongs_to column points to across the page being listed.
    def association_page_ids(col)
      return unless @records && (assoc = @model.reflections[col]) && assoc.macro == :belongs_to
      (@association_page_ids ||= {})[col] ||= @records.map { |r| r[assoc.foreign_key] }.compact.uniq
    end

    # A column the model searches itself: its class method
    # vs_search_<column>(query, condition, user:) (condition: the advanced
    # search's operator, value1, value2), returning the query narrowed; in
    # place of its search_sql, for what SQL alone can't say (the person
    # searching: "mine", their groups; a JSON lookup)
    def search_hook(col)
      name = "vs_search_#{col}"
      name if @model.respond_to?(name)
    end

    def search_joins(query, col)
      if @config['columns'][col]['association']
        return query if @model.reflections[col].options[:class_name] == @model.name
        return query if @model.reflections[col].polymorphic? # (no one table to join: its search_sql stands alone, a subquery)
        @config['search']['joins'].key?(col) ? query.left_joins(col.to_sym => @config['search']['joins'][col]) : query.left_joins(col.to_sym)
      elsif @config['columns'][col].key?('joins') && @config['search']['joins'].key?(@config['columns'][col]['joins'].to_s)
        query.left_joins(@config['columns'][col]['joins'] => @config['search']['joins'][@config['columns'][col]['joins'].to_s])
      else
        query
      end
    end

    # One advanced search condition. Text operators compare the value as text
    # (any column type); number and date operators skip values that are not
    # numbers or dates; "not equals" and "not contains" keep empty values.
    def search_condition(query, sql, v, ui = nil)
      value1 = v['value1'].to_s
      value2 = v['value2'].to_s
      text = "(#{sql})::text"
      like = ->(pattern) { pattern.sub('*', ActiveRecord::Base.sanitize_sql_like(value1)) }
      case v['operator']
      when 'contains' then query.where("#{text} ILIKE ?", like.('%*%'))
      when 'not_contains' then query.where("COALESCE(#{text}, '') NOT ILIKE ?", like.('%*%'))
      when 'begins_with' then query.where("#{text} ILIKE ?", like.('*%'))
      when 'ends_with' then query.where("#{text} ILIKE ?", like.('%*'))
      when 'equals' then query.where("#{text} = ?", value1)
      when 'not_equals' then query.where("#{text} IS DISTINCT FROM ?", value1)
      when 'is_null' then query.where("#{sql} IS NULL")
      when 'is_not_null' then query.where("#{sql} IS NOT NULL")
      when 'between'
        return query unless search_value?(ui, value1)
        query = query.where("#{sql} >= ?", search_value(ui, value1))
        search_value?(ui, value2) ? query.where("#{sql} <= ?", search_value(ui, value2, upper: true)) : query
      when 'eq', 'gt', 'gte', 'lt', 'lte'
        return query unless search_value?(ui, value1)
        if v['operator'] == 'eq' && ui == 'datetime' # minutes: the whole minute
          return query.where("#{sql} >= ? AND #{sql} <= ?", search_value(ui, value1), search_value(ui, value1, upper: true))
        end
        operator = { 'eq' => '=', 'gt' => '>', 'gte' => '>=', 'lt' => '<', 'lte' => '<=' }[v['operator']]
        query.where("#{sql} #{operator} ?", search_value(ui, value1, upper: %w[gt lte].include?(v['operator'])))
      else query
      end
    end

    # A has-many column shown as a count, searched as one (search_ui: count,
    # its default; number: by how many only): how many of its children the
    # user may read, compared as a number (=, >, >=, <, <=, between; none,
    # any); count's text operators: by their names (its search_sql) instead. Plain, polymorphic (as:) or
    # through one has-many to a belongs_to (Users' Licenses, through their
    # links). Nil otherwise (as text, or as before).
    COUNT_OPERATORS = %w[between eq gt gte lt lte is_null is_not_null].freeze

    def children_count_condition(query, col, v)
      ui = @config['columns'][col]['search_ui'].to_s
      return nil unless @config['columns'][col]['association'] && %w[number count].include?(ui)
      return nil if ui == 'count' && !COUNT_OPERATORS.include?(v['operator'].to_s) # (their names: as text)
      sql = children_count_sql(@model.reflections[col]) or return nil
      case v['operator']
      when 'is_null' then query.where("(#{sql}) = 0")
      when 'is_not_null' then query.where("(#{sql}) > 0")
      else search_condition(query, sql, v, 'number')
      end
    end

    # the count's SQL (correlated to the listed row), or nil (an association it can't count)
    def children_count_sql(assoc)
      return nil unless assoc && assoc.macro == :has_many && assoc.scope.nil?
      klass = assoc.klass
      readable = if @user.try(:admin?) then nil
                 elsif VueScaffold.unruled_model?(klass) || !klass.respond_to?(:authorized_query) then return '0' # (admins only)
                 else klass.authorized_query(@user, 'read').unscope(:order, :select).select(klass.primary_key).to_sql
                 end
      quote = ->(name) { @model.connection.quote_column_name(name) }
      owner = "#{@model.quoted_table_name}.#{quote.(@model.primary_key)}"
      if assoc.through_reflection?
        through = assoc.through_reflection
        source = assoc.source_reflection
        return nil unless through.macro == :has_many && !through.through_reflection? && through.options[:as].nil? && through.scope.nil? && source.macro == :belongs_to && !source.polymorphic?
        t = "#{through.klass.quoted_table_name} vs_through"
        where = "vs_through.#{quote.(through.foreign_key)} = #{owner}"
        where += " AND vs_through.#{quote.(source.foreign_key)} IN (#{readable})" if readable
        "(SELECT count(*) FROM #{t} WHERE #{where})"
      else
        where = "vs_child.#{quote.(assoc.foreign_key)} = #{owner}"
        where += " AND vs_child.#{quote.(assoc.type)} = #{@model.connection.quote(@model.polymorphic_name)}" if assoc.options[:as]
        where += " AND vs_child.#{quote.(klass.primary_key)} IN (#{readable})" if readable
        scope = klass.unscoped.where_clause.empty? ? '' : " AND vs_child.#{quote.(klass.primary_key)} IN (#{klass.unscoped.select(klass.primary_key).to_sql})"
        "(SELECT count(*) FROM #{klass.quoted_table_name} vs_child WHERE #{where}#{scope})"
      end
    end

    # A has-many column's advanced search, as which of its children match:
    # "any readable child matches" (EXISTS), its negations "no readable child
    # matches" (NOT EXISTS), empty "no readable child". Its search_sql names
    # the child's table, one child at a time: no join, so neither the list's
    # rows repeat nor its children's text is put together for each of them,
    # and an unreadable child never matches. Nil (joined as before): a
    # through, polymorphic or scoped association, or one with search joins.
    def children_search_condition(query, col, v)
      return nil unless @config['columns'][col]['association'] && !@config['search']['joins'].key?(col)
      assoc = @model.reflections[col]
      return nil unless assoc && assoc.macro == :has_many && !assoc.through_reflection? && assoc.options[:as].nil? && assoc.scope.nil?
      klass = assoc.klass
      rows = if @user.try(:admin?) then klass.unscoped
             elsif VueScaffold.unruled_model?(klass) || !klass.respond_to?(:authorized_query) then klass.none # (admins only: as association_guarded_sql)
             else klass.authorized_query(@user, 'read')
             end
      quote = ->(name) { klass.connection.quote_column_name(name) }
      sql = @config['columns'][col]['search_sql']
      ui = @config['columns'][col]['search_ui'].to_s
      return own_children_search_condition(query, assoc, rows.unscope(:order, :select), sql, ui, v) if klass.table_name == @model.table_name
      rows = rows.unscope(:order, :select).select('1')
                 .where("#{klass.quoted_table_name}.#{quote.(assoc.foreign_key)} = #{@model.quoted_table_name}.#{quote.(assoc.active_record_primary_key)}")
      case v['operator']
      when 'is_null' then query.where("NOT EXISTS (#{rows.to_sql})")
      when 'is_not_null' then query.where("EXISTS (#{rows.to_sql})")
      when 'not_contains', 'not_equals'
        positive = v.merge('operator' => v['operator'] == 'not_contains' ? 'contains' : 'equals')
        query.where("NOT EXISTS (#{search_condition(rows, sql, positive, ui).to_sql})")
      else query.where("EXISTS (#{search_condition(rows, sql, v, ui).to_sql})")
      end
    end

    # A tree's children (its own table: a correlated subquery would name
    # the same table twice, the child the parent): the rows whose key is a
    # matching child's parent, found apart (uncorrelated); search_sql names
    # the child's table as itself (domains.name)
    def own_children_search_condition(query, assoc, rows, sql, ui, v)
      klass = assoc.klass
      owner = "#{@model.quoted_table_name}.#{@model.connection.quote_column_name(assoc.active_record_primary_key)}"
      parents = ->(scope) { scope.where.not(assoc.foreign_key => nil).select(klass.arel_table[assoc.foreign_key]).to_sql }
      case v['operator']
      when 'is_null' then query.where("#{owner} NOT IN (#{parents.(rows)})")
      when 'is_not_null' then query.where("#{owner} IN (#{parents.(rows)})")
      when 'not_contains', 'not_equals'
        positive = v.merge('operator' => v['operator'] == 'not_contains' ? 'contains' : 'equals')
        query.where("#{owner} NOT IN (#{parents.(search_condition(rows, sql, positive, ui))})")
      else query.where("#{owner} IN (#{parents.(search_condition(rows, sql, v, ui))})")
      end
    end

    # Searches of their own: a range (contains a value, overlaps a span), an
    # array (has an item), a file (has one or none; its name, type, size);
    # nil for the others.
    def typed_search_condition(query, col, v)
      ui = @config['columns'][col]['search_ui'].to_s
      return nil unless %w[range array file].include?(ui) && @model.columns_hash.key?(col)
      options = @config['columns'][col]['options'] || {}
      column = "#{@model.quoted_table_name}.#{@model.connection.quote_column_name(col)}"
      operator = v['operator'].to_s
      return query.where("#{column} IS NULL") if operator == 'is_null'
      return query.where("#{column} IS NOT NULL") if operator == 'is_not_null'
      value1, value2 = v['value1'].to_s, v['value2'].to_s
      return file_search_condition(query, col, column, operator, value1, value2, v['unit'].to_s) if ui == 'file'
      kind = ui == 'range' ? options['range_of'].to_s : options['array_of'].to_s
      bound_ui = { 'integer' => 'number', 'decimal' => 'number', 'date' => 'date', 'datetime' => 'datetime' }[kind]
      bound = ->(text, upper: false) { bound_ui ? search_value(bound_ui, text, upper: upper) : text }
      valid = ->(text) { !bound_ui || search_value?(bound_ui, text) }
      if ui == 'range'
        subtype = { 'int4range' => 'integer', 'int8range' => 'bigint', 'numrange' => 'numeric', 'daterange' => 'date', 'tsrange' => 'timestamp', 'tstzrange' => 'timestamptz' }[@model.columns_hash[col].sql_type]
        return query unless subtype
        case operator
        when 'range_contains'
          return query unless valid.(value1)
          return query.where("#{column} && #{@model.columns_hash[col].sql_type}(?::#{subtype}, ?::#{subtype}, '[]')", bound.(value1), bound.(value1, upper: true)) if kind == 'datetime' # (its minute)
          query.where("#{column} @> ?::#{subtype}", bound.(value1))
        when 'range_overlaps'
          from = valid.(value1) && value1.present? ? bound.(value1) : nil
          to = valid.(value2) && value2.present? ? bound.(value2, upper: true) : nil
          return query if from.nil? && to.nil?
          query.where("#{column} && #{@model.columns_hash[col].sql_type}(?::#{subtype}, ?::#{subtype}, '[]')", from, to)
        else query
        end
      else # an array
        case operator
        when 'has_item'
          return query unless value1.present? && valid.(value1)
          if kind == 'datetime' # an item in that minute
            query.where("EXISTS (SELECT 1 FROM unnest(#{column}) AS item WHERE item >= ? AND item <= ?)", bound.(value1), bound.(value1, upper: true))
          else
            query.where("? = ANY (#{column})", bound.(value1))
          end
        when 'not_has_item'
          return query unless value1.present? && valid.(value1)
          query.where("NOT (? = ANY (COALESCE(#{column}, '{}')))", bound.(value1))
        else search_condition(query, search_sql_for(col), v, 'string') # contains, begins with, ...: its items as text
        end
      end
    end

    FILE_SIZE_UNITS = { 'B' => 1, 'KB' => 1024, 'MB' => 1024**2, 'GB' => 1024**3 }.freeze

    # A file's name (contains, equals), size (larger, smaller, between: in the
    # unit chosen, MB by default) or type (is, is not: a kind of
    # Attachments::FILE_TYPES), from its entry in __vs_data__; each needs a
    # file.
    def file_search_condition(query, col, column, operator, value1, value2, unit)
      name = VueScaffold::Attachments.entry_sql(@model, col, 'filename')
      size = VueScaffold::Attachments.size_search_sql(@model, col)
      bytes = ->(text) do
        number = Float(text.strip, exception: false)
        number && number.finite? && number >= 0 && number < 1e15 ? (number * (FILE_SIZE_UNITS[unit.upcase] || FILE_SIZE_UNITS['MB'])).round : nil
      end
      query = query.where("#{column} IS NOT NULL") if operator.start_with?('file_')
      case operator
      when 'file_name_contains'
        value1.present? ? query.where("#{name} ILIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(value1)}%") : query
      when 'file_name_equals'
        value1.present? ? query.where("lower(#{name}) = lower(?)", value1) : query
      when 'file_size_gt' then bytes.(value1) ? query.where("#{size} > ?", bytes.(value1)) : query
      when 'file_size_lt' then bytes.(value1) ? query.where("#{size} < ?", bytes.(value1)) : query
      when 'file_size_between'
        query = query.where("#{size} >= ?", bytes.(value1)) if bytes.(value1)
        bytes.(value2) ? query.where("#{size} <= ?", bytes.(value2)) : query
      when 'file_type_is', 'file_type_is_not'
        sql = VueScaffold::Attachments.type_sql(@model, col, value1) or return query
        operator == 'file_type_is' ? query.where(sql) : query.where("NOT COALESCE(#{sql}, false)")
      else query
      end
    end

    # What a model has to say after a save (record.vs_save_notice(user):
    # { label:, text: }, or nil), shown as a warning dialog
    def save_notice(record)
      notice = record.try(:vs_save_notice, @user)
      @json['_message_'] = { css_class: 'is-warning', label: notice[:label], text: ERB::Util.h(notice[:text]) } if notice
    end

    def search_value?(ui, value)
      return false if value.empty?
      case ui
      when 'number' then Float(value, exception: false).present?
      when 'duration' then duration_seconds(value).present?
      when 'date' then (Date.iso8601(value) rescue nil).present?
      when 'datetime' then (search_time_zone.parse(value) rescue nil).present?
      when 'time' then value.match?(/\A\d{1,2}:\d{2}(:\d{2})?\z/)
      else true
      end
    end

    # A duration search (search_ui: :duration, on a column of seconds): the
    # client's "h:m:s", or a number of seconds; nil when neither.
    def duration_seconds(value)
      return Float(value, exception: false) unless value.include?(':')
      parts = value.split(':')
      return nil unless parts.size == 3 && parts.all? { |part| part.match?(/\A\d+\z/) }
      hours, minutes, seconds = parts.map(&:to_i)
      hours * 3600 + minutes * 60 + seconds
    end

    # date-time inputs have minute precision: an upper bound is the end of
    # its minute. They hold the user's local time: read in the browser's
    # time zone (else the app's), compared as the moment it is.
    def search_value(ui, value, upper: false)
      return duration_seconds(value) if ui == 'duration'
      return (upper && value.size <= 5 ? "#{value}:59" : value) if ui == 'time' # hh:mm, to the end of its minute
      return value unless ui == 'datetime'
      time = search_time_zone.parse(value)
      upper ? time.end_of_minute : time
    end

    def search_time_zone = VueScaffold::RequestContext.time_zone || Time.zone
  end
end
