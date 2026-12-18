module VueScaffold
  class Handler
    # Recycle bin for models declared with `scaffold :auditing`: deleted records
    # are kept as audit entries and can be listed, shown, recovered or expunged.
    module Recycling
      def action_recycle_list
        if @model.recycle_list_authorized_for?(@user)
          # to-many columns count what was deleted along with the record (its
          # nested entries); those the trail can't count are left out
          @config['list']['columns'] = recycle_columns(@config['list']['columns'])
          config = filter_list_config
          config['contextmenu_label'] = config['label']
          config['label'] = "#{I18n.t('audit.actions.recyclebin')} (#{config['label']})"
          config.delete('recycle')
          config['actions'] = {
            'list': { 'enabled' => true, 'method' => 'GET', 'url' => config['route_path'] + '/recycle_list', 'order' => 200, 'icon' => 'fa-sync', 'type' => 'collection', 'label' => I18n.t('scaffold.actions.list') },
            'show': { 'enabled' => true, 'method' => 'GET', 'url' => config['route_path'] + '/:id/recycle_show', 'order' => 300, 'icon' => 'fa-eye', 'type' => 'member', 'label' => I18n.t('scaffold.actions.show') }
          }
          config['actions']['expunge'] = { 'batch' => true, 'enabled' => @model.recycle_expunge_authorized_for?(@user), 'confirm' => true, 'method' => 'DELETE', 'url' => config['route_path'] + '/:id/recycle_expunge', 'order' => 100, 'icon' => 'fa-trash-alt', 'icon_batch' => 'fa-trash-alt', 'type' => 'member', 'label' => I18n.t('audit.actions.expunge') }
          config['actions']['expunge_all'] = { 'enabled' => @model.recycle_expunge_all_authorized_for?(@user), 'confirm' => true, 'confirm_text' => I18n.t('audit.texts.confirm_expunge_all'), 'method' => 'DELETE', 'url' => config['route_path'] + '/recycle_expunge_all', 'order' => 100, 'icon' => 'fa-trash-alt', 'type' => 'collection', 'label' => I18n.t('audit.actions.expunge_all') }
          config['actions']['recover'] = { 'batch' => true, 'enabled' => @model.recycle_recover_authorized_for?(@user), 'method' => 'POST', 'url' => config['route_path'] + '/:id/recycle_recover', 'order' => 200, 'icon' => 'fa-trash-restore', 'icon_batch' => 'fa-trash-restore', 'type' => 'member', 'label' => I18n.t('audit.actions.recover') }
          config['actions']['mark'] = { 'enabled' => config['actions']['expunge']['enabled'] || config['actions']['recover']['enabled'], 'type' => '' }
          config['route_path'] << '/recycle_list'
          # remove search columns of associations
          config['search']['columns'] = config['search']['columns'] & @model.column_names if config['search'].key?('columns')
          config['search']['optional_columns'] = config['search']['optional_columns'] & @model.column_names if config['search'].key?('optional_columns')
          # disable sort columns of associations
          config['columns'].each { |k,v| v['sortable'] = false if !@model.columns_hash.key?(k) }
          # add deleted_at column
          config['columns']['deleted_at'] = { 'css_class' => 'vs-datetime', 'label' => I18n.t('audit.texts.deleted_at'), 'options' => {}, 'search_ui' => 'datetime', 'sortable' => true, 'ui' => 'datetime' }
          config['search']['columns'] << 'deleted_at'
          config['list']['columns'] << 'deleted_at'
          @query = recycled_audits('recycle')
          # checking for search parameters
          @searching = JSON.parse(params['_searching_']) rescue {}
          @searching = {} unless @searching.is_a?(Hash)
          @searching['columns'] = {} unless @searching['columns'].is_a?(Hash)
          @searching['text'] = '' unless @searching['text'].is_a?(String)
          if @searching['columns'].count > 0
            # process advanced search options
            @searching['columns'].each do |k,v|
              json_type = case @model.columns_hash[k].try(:type)
              when :float, :integer, :bigint, :decimal, :money, :oid
                'NUMERIC'
              when :datetime, :timestamptz, :date, :time
                'TIMESTAMP'
              else
                'TEXT'
              end
              sql_column = (k == 'deleted_at' ? 'created_at' : "(data -> 'attributes' ->> '#{k}')::#{json_type}")
              next if v['value1'].to_s.length == 0 && !['is_null', 'is_not_null'].include?(v['operator'])
              next if k != 'deleted_at' && (!@config['columns'].key?(k) || !@model.columns_hash.key?(k) || !column_readable?(k))
              if v['operator'] == 'between'
                @query = @query.where("#{sql_column} >= ?", v['value1'])
                @query = @query.where("#{sql_column} <= ?", v['value2']) if v['value2'].to_s.length > 0
              else
                @query = case v['operator']
                when 'not_contains'
                  @query.where.not("#{sql_column} ILIKE ?", "%#{v['value1']}%")
                when 'contains'
                  @query.where("#{sql_column} ILIKE ?", "%#{v['value1']}%")
                when 'begins_with'
                  @query.where("#{sql_column} ILIKE ?", "#{v['value1']}%")
                when 'ends_with'
                  @query.where("#{sql_column} ILIKE ?", "%#{v['value1']}")
                when 'equals', 'eq'
                  @query.where("#{sql_column} = ?", v['value1'])
                when 'gt'
                  @query.where("#{sql_column} > ?", v['value1'])
                when 'gte'
                  @query.where("#{sql_column} >= ?", v['value1'])
                when 'is_null'
                  @query.where("#{sql_column} IS NULL")
                when 'is_not_null'
                  @query.where("#{sql_column} IS NOT NULL")
                when 'lt'
                  @query.where("#{sql_column} < ?", v['value1'])
                when 'lte'
                  @query.where("#{sql_column} <= ?", v['value1'])
                when 'not_equals'
                  @query.where("#{sql_column} != ?", v['value1'])
                else
                  @query
                end
              end
            end
          end
          if @searching['text'].length > 0
            # process text search
            search_text_sql = []
            @config['search']['text'].each do |col|
              next unless @model.columns_hash.key?(col) && column_readable?(col)
              search_text_sql << "(data -> 'attributes' ->> '#{col}')"
            end
            @query = @query.where("concat(#{search_text_sql.join(",'#{@config['search']['delimiter'] || ' '}',")}) ILIKE ?", "%#{@searching['text']}%") if search_text_sql.count > 0
          end
          # query should be constrained by search and authorization from here
          # get count before applying sorting (at most config.list_count_limit
          # past the page asked for: list_count)
          requested = (JSON.parse(params['_pagination_']) rescue {})
          requested = {} unless requested.is_a?(Hash)
          size = requested['size'].to_s.to_i
          size = ((VueScaffold.preferences_user?(@user) ? @user.data['preferences'].try(:[], 'page_size') : session['page_size']) || 25).to_i if size < 1 || size > 100
          @count, @count_estimated = list_count(@query, requested['page'].to_s.to_i, size)
          # checking for user sort parameters
          @sorting = JSON.parse(params['_sorting_']) rescue {}
          @sorting = {} unless @sorting.is_a?(Hash)
          user_sorting = []
          if @sorting['_order_'].is_a?(Array)
            @sorting['_order_'].each do |col|
              next unless config['columns'].key?(col) && config['columns'][col]['sortable'] && (col == 'deleted_at' || column_readable?(col))
              direction = @sorting[col] == 'sort-down' ? 'asc' : 'desc'
              if @model.columns_hash.key?(col)  # database column sorting
                user_sorting << "(data -> 'attributes' ->> '#{col}') #{direction}"
              elsif col == 'deleted_at'
                user_sorting << "created_at #{direction}"
              end
            end
            @query = @query.reorder((user_sorting + [ 'audits.id' ]).join(',')) if user_sorting.count > 0
          end
          # default sort by
          if user_sorting.count == 0
            @sorting['_default_'] = true
            @sorting['_order_'] = ['deleted_at']
            @sorting['deleted_at'] = 'sort-up'
            @query = @query.reorder("created_at desc, audits.id")
          end
          # pagination
          @pagination = JSON.parse(params['_pagination_']).slice('page', 'size') rescue {}
          @pagination = {} unless @pagination.is_a?(Hash)
          pagination_size = @pagination['size'].to_s.to_i
          pagination_size = ((VueScaffold.preferences_user?(@user) ? @user.data['preferences'].try(:[], 'page_size') : session['page_size']) || 25).to_i if pagination_size < 1 || pagination_size > 100
          pagination_page = @pagination['page'].to_s.to_i
          pagination_page = @count if pagination_page < 0
          if pagination_page * pagination_size >= @count
            page = @count / pagination_size
            page = page + 1 unless @count % pagination_size == 0
            pagination_page = page
          end
          pagination_page = 1 if pagination_page == 0
          pagination_start = ((pagination_page - 1) * pagination_size) + 1
          pagination_start = @count if pagination_start > @count
          pagination_stop = ((pagination_page - 1) * pagination_size ) + pagination_size
          pagination_stop = @count if pagination_stop > @count
          @pagination['page'] = pagination_page
          @pagination['size'] = pagination_size
          @pagination['total'] = @count
          @pagination['estimated'] = true if @count_estimated # (at least that many)
          @pagination['text'] = I18n.t('scaffold.view.pagination')
          @query = @query.offset((pagination_page - 1) * pagination_size).limit(pagination_size)
          @status = I18n.t('scaffold.status.listing', label: "#{I18n.t('scaffold.texts.recyclebin')} (#{VueScaffold.human_model_name(@model, count: @count)})".downcase, start: pagination_start, stop: pagination_stop, total: count_text)
          items = []
          page = @query.to_a
          @count_maps = recycle_counts(@config['list']['columns'], page.map(&:id), page.map(&:item_id))
          page.each do |audit|
            record = @model.new(VueScaffold::Attachments.restore_attributes(@model, (audit.data['attributes'] || {}).slice(*@model.column_names))) # (a column dropped since: left out)
            recoverable = record.valid? # before the column hooks, which may change the record they're given
            item = get_recycle_list_column_values(record, audit)
            item['id'] = audit.id
            actions = {}
            config['actions'].each { |k,v| actions[k] = v['enabled'] unless k == 'mark' }
            actions['recover'] = false unless recoverable
            item['_actions_'] = actions
            item['_label_'] = record.to_label
            item['_highlight_'] = false
            item['_mark_'] = false
            item['_scaffold_'] = nil
            item['_panel_'] = nil
            items << item
          end
          @json.merge!({
            '_scaffold_': {
              config: config,
              items: items,
              nesting: @nesting,
              pagination: @pagination,
              preferences: scaffold_preferences, # (the list's: hidden columns, their order)
              searching: @searching,
              sorting: @sorting
            }
          })
          @json['_execjs_'] = "this.$emit('close')" if items.count == 0
          respond(@json, :ok)
        else
          halt(refusal_status)
        end
      end

      def action_recycle_expunge
        return halt(refusal_status) unless @model.recycle_expunge_authorized_for?(@user)
        params_ids = params['_batch_'].is_a?(Array) ? params['_batch_'].map { |h| h['id'] } : [ params['id'] ]
        # only this model's deleted records the user may expunge
        ids = recycled_audits('expunge').where(id: params_ids).pluck(:id)
        return halt(:not_found) if ids.count == 0
        ids = VueScaffold::Audit.transaction { recycle_close(open_deletions(ids), 'expunged') }
        return halt(:not_found) if ids.count == 0 # (closed meanwhile: recovered, or expunged)
        @status = ids.count > 1 ? "#{I18n.t('scaffold.batch.label')} (#{ids.count}): #{I18n.t('audit.texts.expunged', label: VueScaffold.human_model_name(@model, count: 2).downcase)}" : I18n.t('audit.texts.expunged', label: @model.model_name.human.downcase)
        @json['_refresh_'] = 'parent'
        @json['_unmark_'] = true if params.key?('_batch_')
        respond(@json, :ok)
      end

      def action_recycle_expunge_all
        return halt(refusal_status) unless @model.recycle_expunge_all_authorized_for?(@user)
        ids = recycled_audits('expunge').ids
        return halt(:ok) if ids.count == 0
        ids = VueScaffold::Audit.transaction { recycle_close(open_deletions(ids), 'expunged') }
        @status = I18n.t('audit.texts.expunged_all', count: ids.count, label: VueScaffold.human_model_name(@model, count: ids.count).downcase)
        @json['_refresh_'] = 'parent'
        respond(@json, :ok)
      end

      # Recovers each selected record with everything deleted along with it
      # (its subtree), all or nothing per record: a record that would break a
      # uniqueness rule (an index, or a validation only) or whose parent no
      # longer exists is left in the recycle bin and reported; the others are
      # recovered.
      def action_recycle_recover
        return halt(refusal_status) unless @model.recycle_recover_authorized_for?(@user)
        ids = params['_batch_'].is_a?(Array) ? params['_batch_'].map { |h| h['id'] } : [ params['id'] ]
        audits = recycled_audits('recover').where(id: ids).to_a
        return halt(:not_found) if audits.empty?
        VueScaffold::Audit.transaction do # (the deletions locked: a recover and an expunge at once can't both close one)
          audits = open_deletions(audits.map(&:id))
          recycle_recover_locked(audits) if audits.any?
        end
        return halt(:not_found) if audits.empty? # (closed meanwhile)
        @json['_refresh_'] = 'parent'
        @json['_unmark_'] = true if params.key?('_batch_')
        respond(@json, :ok)
      end

      # (action_recycle_recover's, its deletions locked and still open)
      def recycle_recover_locked(audits)
        recovered = Hash.new { |h, k| h[k] = [] } # model => recovered record ids
        recovered_audit_ids = []
        recovered_roots = []
        failures = []
        audits.each do |audit|
          record = recycle_record(@model, audit)
          if record.respond_to?(:authorized_for?) && !record.authorized_for?(@user, 'recover')
            failures << I18n.t('audit.texts.recover_failed', label: record.to_label, reason: I18n.t('scaffold.errors.unauthorized'))
            next
          end
          result = recover_tree(audit)
          if result[:error]
            failures << I18n.t('audit.texts.recover_failed', label: result[:label] || record.to_label, reason: result[:error])
          else
            result[:records].each { |model, model_ids| recovered[model].concat(model_ids) }
            recovered_audit_ids.concat(result[:audit_ids])
            recovered_roots << audit
          end
        end
        recovered.each do |model, model_ids|
          model.recycle_recover_callback(model_ids) if model.respond_to?(:recycle_recover_callback)
          VueScaffold::Live.changed_ids(model, model_ids, 'created') if model.respond_to?(:vs_scaffolded?) && model.vs_scaffolded?
        end
        if recovered_audit_ids.count > 0
          recycle_close(recovered_roots, 'recovered', recovered_audit_ids)
          count = (recovered[@model] || []).count
          @status = count > 1 ? "#{I18n.t('scaffold.batch.label')} (#{count}): #{I18n.t('audit.texts.recovered', label: VueScaffold.human_model_name(@model, count: 2).downcase)}" : I18n.t('audit.texts.recovered', label: @model.model_name.human.downcase)
        end
        @json['_message_'] = { css_class: 'is-danger', label: I18n.t('audit.actions.recover'), text: failures.map { |f| ERB::Util.h(f) }.join('<br>') } if failures.any?
      end
      private :recycle_recover_locked

      def action_recycle_show
        @audit = recycled_audits('recycle').find_by(id: params['id'])
        return halt(:not_found) unless @audit
        @record = recycle_record(@model, @audit) # (columns that no longer exist are ignored)
        if @model.recycle_show_authorized_for?(@user, @record)
          @config['show']['columns'] = @config['show']['columns'].select { |col| column_readable?(col) } # hidden columns, notes without the comment permission (deleting while iterating skipped columns)
          if @model.respond_to?(:authorized_query)
            @config['show']['columns'].delete('permissions') unless @user.try(:admin?) || %w[VueScaffold::Group VueScaffold::User].include?(@model.name) # was `@model == Role`, an undefined constant
          end
          @config['show']['columns'] = recycle_columns(@config['show']['columns'])
          @status = I18n.t('scaffold.status.showing', label: @model.model_name.human.downcase)
          @json['_panel_'] = { 'nesting': !!params['_id_'], id: @audit.id, components: get_recycle_show_components, groups: @config['show']['groups'] || [], # (as the record's Properties: the panel needs groups)
                               label: "#{I18n.t('scaffold.actions.show')} (#{@model.model_name.human})" }
          respond(@json, :ok)
        else
          halt(refusal_status)
        end
      end

      private

      # Closes deletions (top-level 'deleted' entries) recovered or expunged
      # (event), keeping the trail as written: for each, a tree of its own,
      # by whoever does it, as the deletion's of the records it brings back or
      # expunges (`ids`: those, else everything deleted with it), each entry
      # pointing to its deletion (data: audit_id, and the record's label
      # then, for when the deletion is gone with the audit retention). The
      # deletions are only marked out of the recycle bin (meta: recycled).
      # The deletions of `ids` still open (not recovered nor expunged),
      # locked for this transaction
      def open_deletions(ids) = VueScaffold::Audit.unscoped.where(id: ids).where("(audits.meta ->> 'recycled') IS NULL").lock.to_a

      def recycle_close(roots, event, ids = nil)
        return [] if roots.empty?
        ids ||= roots.map(&:id) + VueScaffold::Audit.nested_children_ids(roots.map(&:id), nil, 'deleted')
        closing = ids.to_set
        VueScaffold::Audit.unscoped.where(id: ids).where("(audits.meta ->> 'recycled') IS NULL")
                          .update_all([ "meta = COALESCE(meta, '{}'::jsonb) || jsonb_build_object('recycled', ?::text)", event ])
        roots.each do |root|
          top = VueScaffold::Audit.generate(event: event, item_type: root.item_type, item_id: root.item_id, parent_id: nil, object_data: recycle_pointer(root))
          subtree = VueScaffold::Audit.unscoped.reorder(:created_at, :id).where(id: VueScaffold::Audit.nested_children_ids([ root.id ], nil, 'deleted') & ids).to_a
          next if subtree.empty?
          made = { root.id => top.id }
          entries = []
          pending = subtree.select { |entry| closing.include?(entry.id) }
          while pending.any? # parents first (a child's entry under its parent's)
            ready, pending = pending.partition { |entry| made.key?(entry.parent_id) }
            break if ready.empty?
            ready.each do |entry|
              made[entry.id] = SecureRandom.uuid_v7
              entries << VueScaffold::Audit.new(id: made[entry.id], parent_id: made[entry.parent_id], event: event, item_type: entry.item_type, item_id: entry.item_id,
                                                operator: top.operator, ip_address: top.ip_address, location: top.location, created_at: top.created_at, data: recycle_pointer(entry))
            end
          end
          VueScaffold.trusted_write { VueScaffold::Audit.import(entries, validate: false, timestamps: false) } if entries.any?
        end
        roots.map(&:id)
      end

      # What a recovery's or an expunge's entry keeps of a deletion: where it
      # is, and the record's label then
      def recycle_pointer(deletion)
        model = deletion.item_type.safe_constantize
        label = (recycle_record(model, deletion).to_label.to_s rescue nil) if model
        { 'audit_id' => deletion.id, 'label' => label.presence }.compact
      end

      # Top-level deleted records of the model (in the nesting parent, when
      # nested) that the user may see under `permission` (none recovered or
      # expunged since: recycle_close).
      def recycled_audits(permission)
        query = VueScaffold::Audit.unscoped.where(item_type: @model.name, event: 'deleted').where("(audits.meta ->> 'recycled') IS NULL")
                                   .where("audits.parent_id IS NULL OR (audits.meta ->> 'detached') = 'true'") # (top-level: or left out of its parent's recovery)
        query = query.where("(data -> 'attributes' ->> '#{@nesting_parent_association.foreign_key}') = ?", @nesting_parent_id) if @nesting_parent_association
        @model.recycle_scope(@user, query, permission)
      end

      # The record a deleted-audit entry describes (columns that no longer
      # exist are ignored).
      def recycle_record(model, audit)
        model.new(VueScaffold::Attachments.restore_attributes(model, (audit.data['attributes'] || {}).slice(*model.column_names)))
      end

      # Re-inserts the record of `root` and the records deleted with it, in one
      # transaction: { records: { model => ids }, audit_ids: } or { error:, label: }.
      #
      # A model may leave some of the children deleted with it out
      # (recycle_recover_detached: model names): they and what was deleted
      # with them stay deleted, moved to their own model's recycle bin.
      def recover_tree(root)
        entries = [ root ] + VueScaffold::Audit.unscoped.where(id: VueScaffold::Audit.nested_children_ids([ root.id ], nil, 'deleted')).to_a
        detached_types = @model.respond_to?(:recycle_recover_detached) ? Array(@model.recycle_recover_detached).map(&:to_s) : []
        detached = entries.select { |e| e.parent_id == root.id && detached_types.include?(e.item_type) }
        if detached.any?
          left_out = detached.map(&:id) + VueScaffold::Audit.nested_children_ids(detached.map(&:id), nil, 'deleted')
          entries = entries.reject { |e| left_out.include?(e.id) }
        end
        by_model = entries.group_by(&:item_type).to_h { |type, list| [ type.safe_constantize, list ] }
        return { error: I18n.t('scaffold.errors.not_found') } if by_model.key?(nil)
        # uniqueness rules, including those enforced only by validations
        entries.each do |entry|
          record = recycle_record(entry.item_type.constantize, entry)
          record.class.validators.grep(ActiveRecord::Validations::UniquenessValidator).each { |v| v.validate(record) }
          return { error: record.errors.full_messages.to_sentence, label: record.to_label } if record.errors.any?
        end
        records = {}
        claims = [] # (replication: each record's unique values claimed across the cluster first, as its save would)
        committed = false
        ActiveRecord::Base.transaction(requires_new: true) do
          recycle_insert_order(by_model.keys).each do |model|
            list = by_model[model]
            claimed = VueScaffold::Replication::Claiming.claim_records!(model, list.map { |e| recycle_record(model, e) })
            if (refused = claimed[:refused])
              claimed[:status] == :taken ? (@recover_conflict = refused.to_label) : (@recover_busy = refused.to_label)
              raise ActiveRecord::Rollback
            end
            claims.concat(claimed[:claims])
            result = model.import(list.map { |e| VueScaffold::Attachments.restore_attributes(model, (e.data['attributes'] || {}).slice(*model.column_names)) }, on_duplicate_key_ignore: true, validate: false, timestamps: false)
            if result.ids.count < list.count # an index conflict the validations did not see
              missing = list.find { |e| !result.ids.map(&:to_s).include?(e.item_id.to_s) }
              @recover_conflict = recycle_record(model, missing).to_label
              raise ActiveRecord::Rollback
            end
            records[model] = result.ids
          end
          # the records deleted along with it come back too: each must be the
          # user's to recover, now that they are back under their parents
          # (their model's own rules, visitors' by the Anonymous group)
          back = entries.drop(1).group_by(&:item_type).flat_map { |type, list| type.constantize.where(id: list.map(&:item_id)).to_a }
          ids = back.group_by(&:class).transform_values { |list| list.map(&:id) } # one query per model
          recovered = entries.to_set { |entry| [ entry.item_type.to_s, entry.item_id.to_s ] }
          refused = back.find do |record|
            next false if VueScaffold::Auditable.grant_on?(record, recovered) # (a recovered record's grants: back with it)
            next false unless record.class.respond_to?(:recycle_recover_authorized_for?)
            !record.class.recycle_recover_authorized_for?(@user, record, { constraints: ids[record.class] })
          end
          if refused
            @recover_refused = VueScaffold.refusal_label(refused, @user)
            raise ActiveRecord::Rollback
          end
          committed = true
        end
        claims.each { |id, wanted| VueScaffold::Replication::Claiming.withdraw!(id, wanted) } unless committed
        if @recover_busy
          label, @recover_busy = @recover_busy, nil
          return { error: I18n.t('replication.claim_busy', default: "Couldn't check this with the other sites; try again."), label: label }
        end
        if @recover_refused
          label, @recover_refused = @recover_refused, nil
          return { error: I18n.t('scaffold.errors.cascade_recover_denied', label: label), label: label }
        end
        if @recover_conflict
          label, @recover_conflict = @recover_conflict, nil
          return { error: I18n.t('errors.messages.taken'), label: label }
        end
        # (left out: their bin lists them on their own now, marked so in
        # meta; the entries themselves, under their parent's, unchanged)
        VueScaffold::Audit.unscoped.where(id: detached.map(&:id)).update_all("meta = COALESCE(meta, '{}'::jsonb) || '{\"detached\": \"true\"}'::jsonb") if detached.any?
        { records: records, audit_ids: entries.map(&:id) }
      rescue ActiveRecord::InvalidForeignKey
        { error: I18n.t('audit.texts.recover_missing_parent') }
      end

      # Models in an order that inserts parents before the records that
      # belong to them (records of one model go in one statement, so a tree
      # within a model is fine).
      def recycle_insert_order(models)
        pending = models.dup
        ordered = []
        until pending.empty?
          ready = pending.find do |model|
            model.reflect_on_all_associations(:belongs_to).none? { |a| !a.polymorphic? && a.klass != model && pending.include?(a.klass) }
          end
          ready ||= pending.first # a cycle between models: keep the given order
          ordered << pending.delete(ready)
        end
        ordered
      end

      # Columns worth showing for deleted records. A to-many column is kept
      # when the trail can count it at deletion time: its children are audited
      # (each was deleted along with the record, as an entry nested under the
      # record's), or it is the record's own audits.
      def recycle_columns(columns)
        columns.select do |col|
          next true unless @config.dig('columns', col.to_s, 'association', 'multiple')
          col.to_s == 'audits' || recycle_counted?(@model.reflect_on_association(col)) || model_recycle_count(col, []).is_a?(Hash)
        end
      end

      # a count the model gives itself (self.recycle_count: live records
      # reached through those deleted along, a user's grants), or nil
      def model_recycle_count(col, audit_ids)
        @model.respond_to?(:recycle_count) ? @model.recycle_count(col, audit_ids, @user) : nil
      end

      # the children Auditable#audit_destroy_helper deletes and records along
      # with the record: has_many/has_one of audited models declaring
      # dependent: :destroy or :delete_all, or whose foreign key cascades;
      # through an association, those children's own (a :delete_all's
      # children keep theirs)
      def recycle_counted?(assoc)
        return false unless assoc && %i[has_many has_one].include?(assoc.macro)
        if assoc.options[:through]
          through = assoc.through_reflection
          return recycle_counted?(through) && VueScaffold::Auditable.dependent_of(through) != :delete_all && VueScaffold::Auditable.cascades?(assoc.source_reflection)
        end
        VueScaffold::Auditable.cascades?(assoc)
      rescue NameError
        false
      end

      # { column => { deleted entry id (record's audits: record id) => count } }
      # for the to-many columns shown, from the entries deleted along with the
      # records (nested under each record's deleted entry).
      def recycle_counts(columns, audit_ids, record_ids)
        map = {}
        columns.map(&:to_s).each do |col|
          next unless @config.dig('columns', col, 'association', 'multiple')
          if col == 'audits'
            map[col] = VueScaffold::Audit.unscoped.where(item_type: @model.vs_audit_item_types, item_id: record_ids).group(:item_id).count(:id)
            next
          end
          if (counts = model_recycle_count(col, audit_ids)).is_a?(Hash)
            map[col] = counts
            next
          end
          assoc = @model.reflect_on_association(col)
          next unless recycle_counted?(assoc)
          if assoc.options[:through] # children of the children deleted along with it
            through = VueScaffold::Audit.unscoped.where(event: 'deleted', item_type: assoc.through_reflection.klass.name, parent_id: audit_ids).pluck(:id, :parent_id).to_h
            counts = VueScaffold::Audit.unscoped.where(event: 'deleted', item_type: assoc.source_reflection.klass.name, parent_id: through.keys).group(:parent_id).count(:id)
            map[col] = counts.each_with_object(Hash.new(0)) { |(through_id, n), sum| sum[through[through_id]] += n }
          else
            deleted = VueScaffold::Audit.unscoped.where(event: 'deleted', item_type: assoc.klass.name, parent_id: audit_ids)
            (count_conditions(col) || {}).each { |column, value| deleted = value.nil? ? deleted.where("audits.data -> 'attributes' ->> ? IS NULL", column.to_s) : deleted.where("audits.data -> 'attributes' ->> ? = ?", column.to_s, value.to_s) } # (as they were deleted; nil: none)
            map[col] = deleted.group(:parent_id).count(:id)
          end
        end
        map
      end

      def get_recycle_list_column_values(record, audit)
        # String key: recycle_list later sets item['id'] to the audit id, which the
        # client needs. A symbol :id here produced a duplicate "id" key.
        item = { 'id' => record.id }
        @config['list']['columns'].each do |col|
          next if col == @nesting_parent_inverse_association_column
          next unless column_readable?(col) # (hidden: not sent, as in the list's config)
          if @count_maps.key?(col.to_s) # deleted along with it (before column hooks: they read live tables)
            item[col] = { 'style' => nil, 'value' => @count_maps[col.to_s][col.to_s == 'audits' ? record.id : audit.id] || 0 }
          elsif respond_to?("#{@model.model_name.singular}_#{col}_column")  # model column helper value
            item[col] = send("#{@model.model_name.singular}_#{col}_column", record, @config['columns'][col])
          elsif respond_to?("#{col}_column")  # column helper value
              item[col] = send("#{col}_column", record, @config['columns'][col])
          elsif @config['columns'][col]['form_ui'].to_s == 'file' # its name and size (no download: the record is gone)
            item[col] = { 'style' => nil, 'value' => VueScaffold::Attachments.info(record, col) }
          elsif @config['columns'][col].key?('association') && !@config['columns'][col]['association']['multiple']
            associated = record.send(col)
            item[col] = { 'style' => nil, 'value' => (associated.to_label if association_readable?(associated)) } # (a record they can't read: no name)
          else
            item[col] = { 'style' => nil, 'value' => VueScaffold::Model.client_value(@model, col, record.try(col)) }
          end
          item[col].delete('link')
          item[col].delete(:link)
        end
        item['deleted_at'] = { 'style' => nil, 'value' => audit.created_at }
        item
      end

      def get_recycle_show_components
        components = []
        counts = recycle_counts(@config['show']['columns'], [ @audit.id ], [ @record.id ])
        @config['show']['columns'].each do |col|
          ui = @config['columns'][col]['ui']
          next if ui.nil? || col == @nesting_parent_inverse_association_column
          options = @config['columns'][col]['options'] || {}
          options['readonly'] = true
          if counts.key?(col.to_s) # deleted along with it
            value = counts[col.to_s][col.to_s == 'audits' ? @record.id : @audit.id] || 0
          elsif respond_to?("#{@model.model_name.singular}_#{col}_show_column")  # model column show helper value
            value = send("#{@model.model_name.singular}_#{col}_show_column", @record, @config['columns'][col])
          elsif respond_to?("#{col}_show_column")  # column show helper value
            value = send("#{col}_show_column", @record, @config['columns'][col])['value'] rescue nil
          elsif respond_to?("#{@model.model_name.singular}_#{col}_column")  # model column helper value
            value = send("#{@model.model_name.singular}_#{col}_column", @record, @config['columns'][col])['value'] rescue nil
          elsif respond_to?("#{col}_column")  # column helper value
            value = send("#{col}_column", @record, @config['columns'][col])['value'] rescue nil
          elsif @config['columns'][col].key?('association')
            if @config['columns'][col]['association']['multiple'] # (the bin's own count, as its list shows)
              value = recycle_counts([ col ], [ @audit.id ], [ @record.id ]).dig(col.to_s, col.to_s == 'audits' ? @record.id : @audit.id) || 0
            else
              associated = @record.send(col)
              value = (associated.to_label if association_readable?(associated)) # (a record they can't read: no name)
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
        components << { 'column' => 'deleted_at', 'label' => I18n.t('audit.texts.deleted_at'), 'value' => @audit.created_at, 'ui' => 'datetime', 'options' => { 'readonly' => true } }
        components
      end
    end
  end
end
