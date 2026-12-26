require 'digest'

module VueScaffold
  class Handler
    # A spreadsheet uploaded into the list (list: { csv_upload: { columns:,
    # key: } }): a batch of form saves, previewed first, never more than the
    # person could do row by row in the form (docs/design/csv-upload.md).
    #
    # POST upload_csv with the file (files[]): kept as the uploader's
    # pending file (Serialization::Pending, as an import's), read, and every
    # row saved as its form would save it (a create or an update request of
    # its own through this handler: prepare, then action_create or
    # action_update, the write guard and all) in a transaction rolled back:
    # the preview, nothing written. Each row: new, changed (old → new),
    # unchanged, or its errors.
    #
    # Rows are matched by the key column(s) among the rows the person's list
    # has (its rule, the nesting's parent): a match is an update, none a
    # create (a key held by a row they can't read fails on the unique value,
    # as the form's create does). The file's header names the list's columns
    # by label (as Download CSV writes them) or name: each is set (in
    # csv_upload: columns, a form field for this person), left as it is (a
    # column of the list they can't set: a downloaded file has those), or
    # refused (no column of the list, or one they can't read: the whole file,
    # before any row). Links (belongs_to) are named by their label, found
    # only among the records the form's select would offer them; never ids.
    module CsvUpload
      # input types a cell can set; others (files, JSON, ranges, durations,
      # an app's own inputs) are left as they are
      SETTABLE_UI = %w[string text textarea integer decimal number date time datetime checkbox select array email url tel color password].freeze
      FORMULA_QUOTE = /\A'[=+\-@\t\r]/ # (Download CSV's quote before a formula-looking cell)
      LINK_LABELS_ALL = 20_000 # a link's selectable records labelled all at once up to this many; more: searched per label
      INLINE_ROWS = 500 # applied in the request up to this many rows; more: in the background (CsvUploadJob)

      # set by CsvUploadJob: this run is the background one (applied here, never queued again)
      attr_writer :csv_upload_in_job, :csv_upload_progress

      def action_upload_csv
        return halt(:not_found) unless @model.vs_csv_upload?
        return halt(:unauthorized) unless @user # (signed in: a visitor never uploads, whatever the Anonymous group may)
        pending = VueScaffold::Serialization::Pending
        token = params['_upload_'].to_s
        if token.present?
          return halt(:bad_request) unless token.match?(pending::TOKEN)
          if params['_cancel_'].present? # (the preview closed: the file isn't kept for nothing)
            pending.cancel(token, import_owner)
            return respond(@json, :ok)
          end
          path = pending.find(token, user: import_owner, model: @model)
          return respond(@json.merge('_reupload_' => true), :ok) unless path # (expired, or kept by another server: sent again)
          filename = pending.meta(token).to_h['filename'].to_s
        else
          file = Array(params['files']).first
          return halt(:bad_request) unless file.respond_to?(:read)
          filename = File.basename(file.try(:original_filename).to_s).presence || 'upload.csv'
          size = file.respond_to?(:size) ? file.size : nil
          return csv_upload_refused(filename, I18n.t('scaffold.csv_upload.too_large', size: ActiveSupport::NumberHelper.number_to_human_size(csv_upload_size))) if size && size > csv_upload_size
          token = pending.keep(file, user: import_owner, model: @model)
          pending.write_meta(token, 'filename' => filename, 'kind' => 'csv_upload')
          path = pending.path(token)
        end
        return csv_upload_refused(filename, I18n.t('scaffold.csv_upload.too_large', size: ActiveSupport::NumberHelper.number_to_human_size(csv_upload_size))) if File.size(path) > csv_upload_size
        csv_upload_run(token, path, filename, apply: params['_apply_'].present?)
      end

      private

      def csv_upload_size = VueScaffold.config.csv_upload_size.to_i.positive? ? VueScaffold.config.csv_upload_size.to_i : 10 * 1024 * 1024
      def csv_upload_limit = VueScaffold.config.csv_upload_limit.to_i.positive? ? VueScaffold.config.csv_upload_limit.to_i : 10_000

      # The preview (apply: false), or the upload applied: the same file as
      # previewed (its hash), read and checked again from scratch, every row
      # as at the preview (its row and version: changed meanwhile, an error),
      # all of it saved or none (any row failing: nothing, and a fresh
      # preview with the reasons). Large files are applied in the background.
      def csv_upload_run(token, path, filename, apply:)
        return @result unless list_query(paginate: false)
        bytes = File.binread(path)
        hash = Digest::SHA256.hexdigest(bytes)
        return csv_upload_refused(filename, I18n.t('scaffold.csv_upload.file_changed'), audit: false) if apply && params['_hash_'].to_s != hash
        begin
          file = VueScaffold::CsvReader.read(bytes, limit: csv_upload_limit)
        rescue VueScaffold::CsvReader::Error => e
          return csv_upload_refused(filename, I18n.t("scaffold.csv_upload.#{e.key}", **e.options))
        end
        plan = csv_upload_plan(file.header, file.rows)
        return csv_upload_refused(filename, plan[:refusal]) if plan[:refusal]
        return csv_upload_queue(token) if apply && !@csv_upload_in_job && file.rows.size > INLINE_ROWS
        rows, applied, counts = csv_upload_rows(plan, file.rows, apply: apply, filename: filename, versions: (csv_upload_versions if apply))
        if applied
          VueScaffold::Serialization::Pending.delete(token) # (done: the file goes)
          @status = I18n.t('scaffold.csv_upload.applied', created: counts['new'].to_i, changed: counts['changed'].to_i)
          @json['_refresh_'] = true
          @json['_message_'] = { 'css_class' => 'is-success', 'label' => I18n.t('scaffold.csv_upload.done'), 'text' => "<p>#{ERB::Util.h(@status)}</p>" }
          return respond(@json.merge('_csv_upload_' => { 'applied' => true, 'file' => filename, 'counts' => csv_upload_counts(counts) }), :ok)
        end
        if apply
          failed = rows.select { |row| row['kind'] == 'error' }.first(20).map { |row| "<li>#{ERB::Util.h(I18n.t('scaffold.csv_upload.line', line: row['line']))}: #{ERB::Util.h(Array(row['errors']).join('; '))}</li>" }
          @json['_message_'] = { 'css_class' => 'is-danger', 'label' => I18n.t('scaffold.csv_upload.not_applied'), 'text' => "<p>#{ERB::Util.h(I18n.t('scaffold.csv_upload.nothing_saved'))}</p><ul>#{failed.join}</ul>" }
        end
        respond(@json.merge('_csv_upload_' => {
          'applied' => false,
          'upload' => token, 'hash' => hash, 'file' => filename,
          'encoding' => file.encoding, 'note' => (I18n.t('scaffold.csv_upload.windows_1252') if file.encoding != 'UTF-8'),
          'set' => plan[:set].values.map { |col| csv_label(col) }, 'kept' => plan[:kept].map { |col| csv_label(col) },
          'counts' => csv_upload_counts(counts),
          'rows' => rows
        }.then { |preview| preview.merge(csv_upload_dialog(preview)) }), :ok)
      end

      PREVIEW_ROWS = 100 # rows the preview dialog lists (errors first); the rest counted

      # the preview as the screen shows it (a confirmation: its title, its
      # text, its button; no button while a row fails)
      def csv_upload_dialog(preview)
        h = ->(text) { ERB::Util.h(text.to_s) }
        t = ->(key, **values) { I18n.t("scaffold.csv_upload.#{key}", **values) }
        counts = preview['counts']
        parts = [ "<p>#{h.(t.(:summary, new: counts['new'], changed: counts['changed'], unchanged: counts['unchanged'], errors: counts['error']))}</p>" ]
        parts << "<p>#{h.(preview['note'])}</p>" if preview['note']
        parts << "<p>#{h.(t.(:columns_set, columns: preview['set'].join(', ')))}</p>" if preview['set'].any?
        parts << "<p>#{h.(t.(:columns_kept, columns: preview['kept'].join(', ')))}</p>" if preview['kept'].any?
        listed = preview['rows'].reject { |row| row['kind'] == 'unchanged' }.sort_by { |row| [ row['kind'] == 'error' ? 0 : 1, row['line'] ] }
        if listed.any?
          lines = listed.first(PREVIEW_ROWS).map do |row|
            what = if row['kind'] == 'error'
                     "<span class=\"has-text-danger\">#{h.(Array(row['errors']).join('; '))}</span>"
                   else
                     Array(row['changes']).map { |label, old, new| old.nil? ? "#{h.(label)}: #{h.(new)}" : "#{h.(label)}: #{h.(old)} → #{h.(new)}" }.join('<br>')
                   end
            "<tr><td>#{row['line'].to_i}</td><td>#{h.(t.("kind_#{row['kind']}"))}</td><td>#{h.(row['label'])}</td><td>#{what}</td></tr>"
          end
          lines << "<tr><td colspan=\"4\">#{h.(t.(:more, rows: listed.size - PREVIEW_ROWS))}</td></tr>" if listed.size > PREVIEW_ROWS
          parts << "<table class=\"table is-narrow is-fullwidth\"><tbody>#{lines.join}</tbody></table>"
        end
        writes = counts['new'] + counts['changed']
        button = if counts['error'].positive?
                   parts << "<p>#{h.(t.(:fix_errors))}</p>"
                   nil
                 elsif writes.zero?
                   parts << "<p>#{h.(t.(:nothing_to_do))}</p>"
                   nil
                 else
                   t.(:button, rows: writes)
                 end
        { 'label' => t.(:preview_title, file: preview['file']), 'text' => parts.join, 'button' => button }
      end

      def csv_upload_counts(counts) = { 'new' => counts['new'].to_i, 'changed' => counts['changed'].to_i, 'unchanged' => counts['unchanged'].to_i, 'error' => counts['error'].to_i }

      # what the preview found, the client sending it back: { line => [id,
      # lock_version] } for a row it matched, { line => nil } for a new one.
      # Only ever compared with what's found again (a row changed or added
      # since: an error), never trusted for anything else.
      def csv_upload_versions
        raw = params['_versions_']
        raw = (JSON.parse(raw) rescue nil) if raw.is_a?(String)
        raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
        return {} unless raw.is_a?(Hash)
        raw.to_h { |line, value| [ line.to_s.to_i, value.is_a?(Array) ? [ value[0].to_s, value[1] ] : nil ] }
      end

      # applied in the background (CsvUploadJob): as the person, its progress
      # and result to their socket, as an import's
      def csv_upload_queue(token)
        pending = VueScaffold::Serialization::Pending
        pending.queued!(token)
        recipient = @current_user || @user
        label = VueScaffold.human_model_name(@model, count: 2)
        pending.write_status(token, recipient, 'state' => 'queued', 'percent' => 0, 'records' => 0, 'label' => label)
        VueScaffold::CsvUploadJob.perform_later(token, {
          'user_id' => @user.id.to_s, 'current_user_id' => (@current_user || @user).id.to_s, 'model' => @model.name,
          'locale' => I18n.locale.to_s, 'ip' => VueScaffold::Audit.data[:ip_address].to_s, 'time_zone' => VueScaffold::RequestContext.time_zone&.tzinfo&.name,
          'params' => params.to_unsafe_h.slice('_upload_', '_hash_', '_versions_', '_nesting_', '_apply_')
        })
        @status = I18n.t('serialization.import_started')
        respond(@json.merge('_import_' => { 'id' => token, 'label' => label }), :ok)
      end

      # The file's columns: { set: { index => col }, kept: [col], key: [col],
      # refusal: why the whole file is refused (or nil) }
      def csv_upload_plan(header, rows)
        upload = @config['list']['csv_upload'] || {}
        allowed = Array(upload['columns'])
        listed = Array(@list_config.dig('list', 'columns')).map(&:to_s)
        names = (listed | allowed).reject { |col| @model.vs_secret_columns.include?(col) || !column_readable?(col) }
        lookup = {}
        names.each do |col|
          [ col, csv_label(col) ].each { |text| lookup[text.to_s.strip.downcase] ||= col }
        end
        creatable = form_fields('create')
        updatable = form_fields('update')
        set = {}
        kept = []
        refused = []
        header.each_with_index do |text, index|
          label = text.to_s.strip
          if label.empty?
            next if rows.all? { |row| row[index].to_s.strip.empty? } # (a spreadsheet's empty column)
            refused << I18n.t('scaffold.csv_upload.unnamed_column', number: index + 1)
            next
          end
          col = lookup[label.downcase]
          next refused << label unless col
          next refused << label if set.value?(col) || kept.include?(col) # (twice in one file)
          field = csv_upload_field(col)
          settable = field && allowed.include?(col) && col != @nesting_parent_inverse_association_column && csv_upload_settable_ui?(col) &&
                     (creatable.include?(field) || updatable.include?(field))
          settable ? set[index] = col : kept << col
        end
        return { refusal: I18n.t('scaffold.csv_upload.refused_columns', columns: refused.join(', ')) } if refused.any?
        key = Array(upload['key'])
        parent = @nesting_parent_inverse_association_column
        missing = key.reject { |col| set.value?(col) || kept.include?(col) || col == parent } # (the nesting's parent: the parent row, never the file)
        return { refusal: I18n.t('scaffold.csv_upload.missing_key', columns: missing.map { |col| csv_label(col) }.join(', ')) } if key.any? && missing.any?
        positions = header.each_with_index.to_h { |text, index| [ lookup[text.to_s.strip.downcase], index ] }
        { set: set, kept: kept, key: key, key_index: key.to_h { |col| [ col, positions[col] ] } }
      end

      # the form field a column sets: an association's foreign key, a
      # column's own name (nil: neither)
      def csv_upload_field(col)
        assoc = @model.reflect_on_association(col.to_sym)
        return nil if assoc && (assoc.macro != :belongs_to || assoc.polymorphic?)
        assoc ? assoc.foreign_key.to_s : col.to_s
      end

      def csv_upload_settable_ui?(col)
        return true if @model.reflect_on_association(col.to_sym)&.belongs_to?
        column = @config.dig('columns', col) || {}
        options = column['options'].is_a?(Hash) ? column['options'] : {}
        return false if options['range_of'] || @model.vs_secret_columns.include?(col)
        SETTABLE_UI.include?(column['form_ui'].to_s)
      end

      # every row, saved in one transaction: rolled back for a preview, or
      # when any row fails; [rows, applied, counts], a row { 'line', 'kind',
      # 'label', 'changes' => [[column, old, new]], 'errors' => [...] }
      def csv_upload_rows(plan, rows, apply: false, filename: nil, versions: nil)
        @csv_links = {}
        @csv_versions = versions
        keyed = rows.each_with_index.map { |row, index| csv_upload_key(plan, row, index) }
        lines_by_key = Hash.new { |hash, key| hash[key] = [] }
        keyed.each_with_index { |(key, _), index| lines_by_key[key] << index + 2 if key }
        results = []
        applied = false
        ActiveRecord::Base.transaction(requires_new: true) do
          parent = VueScaffold::Audit.generate(event: :security, item_type: @model.name, item_id: nil, message: 'csv_uploaded', meta: { 'file' => filename, 'rows' => rows.size, 'created' => 0, 'changed' => 0 }) if apply
          VueScaffold::Audit.nesting(!!parent) do
            csv_upload_each(plan, rows, keyed, lines_by_key, results)
          end
          counts = results.group_by { |row| row['kind'] }.transform_values(&:size)
          raise ActiveRecord::Rollback unless apply && counts['error'].to_i.zero? # (a preview, or a row failing: nothing written)
          VueScaffold::Audit.unscoped.where(id: parent.id).update_all(['meta = meta || ?::jsonb', { 'created' => counts['new'].to_i, 'changed' => counts['changed'].to_i }.to_json])
          applied = true
        end
        [ results, applied, results.group_by { |row| row['kind'] }.transform_values(&:size) ]
      end

      def csv_upload_each(plan, rows, keyed, lines_by_key, results)
        rows.each_with_index do |row, index|
          @csv_upload_progress&.call(index, rows.size)
          line = index + 2
          key, key_error = keyed[index]
          result = { 'line' => line }
          if key_error
            results << result.merge('kind' => 'error', 'errors' => [ key_error ])
            next
          end
          if key && lines_by_key[key].size > 1
            results << result.merge('kind' => 'error', 'errors' => [ I18n.t('scaffold.csv_upload.duplicate_key', lines: lines_by_key[key].join(', ')) ])
            next
          end
          results << csv_upload_row(plan, row, key, result)
        end
      end

      # the row's key values as stored ([value, ...] or nil without a key),
      # or the error reading them
      def csv_upload_key(plan, row, _index)
        return [ nil, nil ] if plan[:key].empty?
        values = plan[:key].map do |col|
          next [ csv_upload_field(col), @nesting_parent_record.id ] if col == @nesting_parent_inverse_association_column
          field, value, error = csv_upload_value(col, row[plan[:key_index][col]])
          return [ nil, "#{csv_label(col)}: #{error}" ] if error
          return [ nil, "#{csv_label(col)}: #{I18n.t('errors.messages.blank')}" ] if value.nil? || value == ''
          [ field, value ]
        end
        [ values, nil ]
      end

      def csv_upload_row(plan, row, key, result)
        values = {}
        errors = []
        plan[:set].each do |index, col|
          field, value, error = csv_upload_value(col, row[index])
          error ? errors << "#{csv_label(col)}: #{error}" : values[field] = value
        end
        return result.merge('kind' => 'error', 'errors' => errors) if errors.any?
        record = key && @query.unscope(:order).where(key.to_h).first
        result['label'] = record&.to_label
        if record
          result['id'] = record.id.to_s
          result['lock_version'] = record.try(:lock_version)
        end
        if @csv_versions # (applying: the row as the preview found it, or changed since)
          expected = @csv_versions.fetch(result['line'], :missing)
          found = record ? [ record.id.to_s, record.try(:lock_version) ] : nil
          return result.merge('kind' => 'error', 'errors' => [ I18n.t('scaffold.errors.stale_record') ]) unless expected == found
        end
        before = record && csv_upload_texts(plan, record)
        sub = csv_upload_handler(record ? 'update' : 'create', record, values)
        answer = sub.prepare
        unless answer
          # a column this row's form doesn't take (Status on a new row, a list
          # on an existing one): fine when its value is what the row has, or
          # would get, anyway (a downloaded file has them); else an error,
          # never silently dropped
          current = record || @model.new
          unset = (values.keys - sub.send(:form_fields, record ? 'update' : 'create')).reject do |field|
            current.has_attribute?(field) && @model.type_for_attribute(field).cast(values[field]) == current[field]
          end
          if unset.any?
            names = plan[:set].values.select { |col| unset.include?(csv_upload_field(col)) }.map { |col| csv_label(col) }
            return result.merge('kind' => 'error', 'errors' => [ I18n.t('scaffold.csv_upload.not_settable', columns: names.join(', ')) ])
          end
          answer = sub.perform(record ? 'update' : 'create')
        end
        case answer.status
        when :created
          result.merge('kind' => 'new', 'changes' => plan[:set].values.map { |col| [ csv_label(col), nil, csv_upload_cell_text(row, plan, col) ] })
        when :ok
          saved = sub.record
          changed = saved && saved.saved_changes.except('updated_at', 'lock_version', VueScaffold::Auditable::COLUMN).any?
          return result.merge('kind' => 'unchanged') unless changed
          after = csv_upload_texts(plan, saved)
          result.merge('kind' => 'changed', 'changes' => plan[:set].values.filter_map { |col| [ csv_label(col), before[col], after[col] ] if before[col] != after[col] })
        when :conflict
          result.merge('kind' => 'error', 'errors' => [ I18n.t('scaffold.errors.stale_record') ])
        when :forbidden, :unauthorized
          result.merge('kind' => 'error', 'errors' => [ I18n.t('scaffold.errors.unauthorized') ])
        else
          result.merge('kind' => 'error', 'errors' => csv_upload_errors(answer.json))
        end
      end

      # a create or update of the row, as its form would send it
      def csv_upload_handler(action, record, values)
        request = values.dup
        request['_nesting_'] = params['_nesting_'] if params['_nesting_'].present?
        if record
          request['id'] = record.id
          request['lock_version'] = record.lock_version if record.respond_to?(:lock_version)
        elsif @nesting_parent_inverse_association
          request[@nesting_parent_inverse_association.foreign_key.to_s] = @nesting_parent_record.id # (as the nested list's New button sends it)
        end
        VueScaffold::Handler.new(model: @model, action: action, params: ActionController::Parameters.new(request), session: @session, path: @path,
                                 verb: record ? 'PUT' : 'POST', user: @user, current_user: @current_user)
      end

      def csv_upload_errors(json)
        errors = json.is_a?(Hash) ? json['errors'] : nil
        messages = if errors.respond_to?(:full_messages)
                     errors.full_messages
                   elsif errors.is_a?(Hash)
                     errors.flat_map { |col, list| Array(list).map { |message| "#{col.to_s == 'base' ? '' : "#{@model.human_attribute_name(col)}: "}#{message}" } }
                   end
        messages.presence || [ I18n.t('scaffold.errors.update') ]
      end

      # the set columns as Download CSV writes them (old → new in the preview)
      def csv_upload_texts(plan, record)
        item = get_list_column_values(record)
        plan[:set].values.to_h { |col| [ col, csv_text(col, item[col]).then { |text| text.nil? ? nil : text.to_s } ] }
      end

      def csv_upload_cell_text(row, plan, col)
        index = plan[:set].key(col)
        row[index].to_s.sub(FORMULA_QUOTE) { |quoted| quoted[1..] }.strip.presence
      end

      # A cell as its form field's value: [field, value, error]. Empty: the
      # column emptied, as clearing the field does.
      def csv_upload_value(col, cell)
        text = cell.to_s
        text = text[1..] if text.match?(FORMULA_QUOTE)
        text = text.strip
        field = csv_upload_field(col)
        assoc = @model.reflect_on_association(col.to_sym)
        return [ field, nil, nil ] if text.empty?
        return [ field, *csv_upload_link(assoc, text) ] if assoc
        column = @config.dig('columns', col) || {}
        options = column['options'].is_a?(Hash) ? column['options'] : {}
        db = @model.columns_hash[col.to_s]
        if db&.array
          items = text.split(/\s*,\s*/).reject(&:empty?).map { |item| csv_upload_scalar(column, options, db, item, item_of: options['array_of']) }
          error = items.find { |_, message| message }&.last
          return error ? [ field, nil, error ] : [ field, items.map(&:first), nil ]
        end
        [ field, *csv_upload_scalar(column, options, db, text) ]
      end

      def csv_upload_scalar(column, options, db, text, item_of: nil)
        ui = (item_of || column['form_ui']).to_s
        if ui == 'select' || (item_of.nil? && options['select'] && ui != 'array')
          value = csv_upload_choice(options['select'], text)
          return value.nil? ? [ nil, I18n.t('scaffold.errors.limits.not_a_choice') ] : [ value, nil ]
        end
        case ui == 'checkbox' || db&.type == :boolean ? :boolean : db&.type
        when :boolean
          truth = csv_upload_boolean(text)
          truth.nil? ? [ nil, I18n.t('scaffold.csv_upload.not_a_boolean') ] : [ truth, nil ]
        when :datetime, :timestamp
          time = (search_time_zone.parse(text) rescue nil)
          time ? [ time.iso8601, nil ] : [ nil, I18n.t('scaffold.csv_upload.not_a_time') ]
        when :date
          date = (Date.iso8601(text) rescue nil)
          date ? [ date.iso8601, nil ] : [ nil, I18n.t('scaffold.csv_upload.not_a_date') ]
        else
          [ text, nil ]
        end
      end

      # a choice by its label as shown, or its value
      def csv_upload_choice(select, text)
        pairs = case select
                when Hash then select.map { |value, label| [ value, label ] }
                when Array then select.map { |option| option.is_a?(Array) ? [ option[0], option.last ] : [ option, option ] }
                else []
                end
        found = pairs.find { |_, label| label.to_s == text } || pairs.find { |value, _| value.to_s == text } ||
                pairs.find { |_, label| label.to_s.casecmp?(text) } || pairs.find { |value, _| value.to_s.casecmp?(text) }
        found&.first&.to_s
      end

      def csv_upload_boolean(text)
        word = text.downcase
        return true if %w[true yes 1 x].include?(word) || word == I18n.t('scaffold.texts.true').to_s.downcase
        return false if %w[false no 0].include?(word) || word == I18n.t('scaffold.texts.false').to_s.downcase
        nil
      end

      # A link by its label, among the records the form's select offers this
      # person (selectable?: the target's rule and vs_select_scope): its key,
      # or the error. One label for several records is an error, never the
      # first of them.
      def csv_upload_link(assoc, text)
        klass = assoc.klass
        not_found = [ nil, I18n.t('scaffold.csv_upload.no_such_record', label: text) ]
        return not_found if VueScaffold.unruled_model?(klass) && !VueScaffold.admin_user?(@user)
        query = klass.respond_to?(:authorized_query) ? klass.authorized_query(@user) : klass.unscoped
        query = klass.vs_select_scope(query) if klass.respond_to?(:vs_select_scope)
        return not_found if VueScaffold.denied_query?(query)
        key = (assoc.options[:primary_key] || klass.primary_key).to_s
        labels = @csv_links.fetch(assoc.name) do
          @csv_links[assoc.name] = if query.unscope(:order, :select, :includes, :preload, :eager_load).count <= LINK_LABELS_ALL
                                     select_labels(klass, query.unscope(:order), key).group_by { |_, label| label.to_s }
                                   else
                                     :search
                                   end
        end
        found = if labels == :search
                  narrowed = klass.respond_to?(:vs_select_search) ? klass.vs_select_search(query, text) : VueScaffold::Model.select_search(klass, query, text)
                  select_labels(klass, narrowed.unscope(:order).limit(LINK_LABELS_ALL), key).select { |_, label| label.to_s == text }
                else
                  labels[text] || labels.select { |label, _| label.casecmp?(text) }.values.flatten(1)
                end
        ids = found.map(&:first).uniq
        return not_found if ids.empty?
        return [ nil, I18n.t('scaffold.csv_upload.ambiguous_record', label: text) ] if ids.size > 1
        [ ids.first, nil ]
      end

      # the whole file refused (a column, the format, its size): nothing read
      # further, and a security entry saying who tried
      def csv_upload_refused(filename, reason, audit: true)
        VueScaffold::Audit.generate(event: :security, item_type: @model.name, item_id: nil, message: 'csv_upload_refused', meta: { 'file' => filename, 'reason' => reason }) if audit
        @json['_message_'] = { 'css_class' => 'is-danger', 'label' => I18n.t('scaffold.csv_upload.refused'), 'text' => "<p>#{ERB::Util.h(reason)}</p>" }
        respond(@json, :unprocessable_entity)
      end
    end
  end
end
