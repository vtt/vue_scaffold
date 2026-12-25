module VueScaffold
  class Handler
    # The list as a spreadsheet (list: { csv: true }): its rows as the
    # person has them, every page (the search they made, the search defaults
    # included, vs_search_<column> hooks too; their sort; the rows under the
    # nesting's parent row), in the columns they see, in their order (those
    # they hid left out), labelled as on the screen. Values as shown: a
    # column hook's value (never its html), an association's label (a row it
    # may not read: none), a choice's label, a file's name, a count. UTF-8
    # (with a byte order mark: spreadsheets read it as such), a header row
    # of the labels.
    #
    # Authorized as the list: the read permission, nothing more (a
    # spreadsheet of what the person reads anyway; not the backup's
    # serialize), through its rule (authorized_query) and column by column
    # (column_readable?); secrets never. Streamed while it's read, in
    # batches; at most VueScaffold.config.csv_download_limit rows (the file
    # name says when it stopped there). An audit entry (security) says who
    # downloaded which list, how it was searched and how many rows it had.
    module CsvDownload
      BATCH = 500
      # a cell a spreadsheet would take for a formula (=, +, -, @, a tab or a
      # carriage return first): a quote before it (OWASP's CSV injection)
      FORMULA = /\A[=+\-@\t\r]/
      NUMBER = /\A-?\d+(\.\d+)?\z/ # (a negative number stays one)

      def action_download_csv
        return halt(:not_found) unless @model.vs_csv_download?
        return @result unless list_query(paginate: false)
        columns = csv_columns
        limit = VueScaffold.config.csv_download_limit.to_i.positive? ? VueScaffold.config.csv_download_limit.to_i : nil
        query = VueScaffold::Attachments.list_select(@query, @model, VueScaffold::Attachments.columns(@model).keys)
        cut = limit && @query.unscope(:order).limit(limit + 1).count(:all) > limit # (more than it takes: the first ones, so named)
        filename = "#{[ @model.vs_path.tr('/', '-'), @nesting_parent_record&.to_label.to_s.parameterize.presence, Time.now.strftime('%Y%m%d-%H%M%S'), ("first-#{limit}" if cut) ].compact.join('-')}.csv"
        context = { ip: VueScaffold::Audit.data[:ip_address].to_s, session: Thread.current[:current_session], user: Thread.current[:current_user], time_zone: VueScaffold::RequestContext.time_zone&.tzinfo&.name }
        audit = VueScaffold::Audit.data.dup
        locale = I18n.locale
        searched = csv_search_text
        stream = lambda do |out|
          rows = 0
          # the request has ended when its body is read: its context again
          VueScaffold::RequestContext.with_request_data(**context) do
            VueScaffold::Audit.set(audit)
            I18n.with_locale(locale) do
              out << "\uFEFF#{csv_line(columns.map { |col| csv_label(col) })}"
              csv_batches(query, limit) do |records|
                records.each do |record|
                  item = get_list_column_values(record)
                  out << csv_line(columns.map { |col| csv_cell(col, item[col]) })
                  rows += 1
                end
              end
            ensure
              # (a download stopped on the way too: what it had by then)
              VueScaffold::Audit.generate(event: :security, item_type: @model.name, item_id: nil, message: searched.empty? ? 'csv_downloaded' : 'csv_downloaded_searched',
                                          meta: { 'rows' => rows, 'search' => searched, 'file' => filename })
            end
          end
        end
        respond({ '_download_' => { 'filename' => filename, 'stream' => stream, 'content_type' => 'text/csv; charset=utf-8' } }, :ok)
      end

      private

      # the list's columns as the person sees them: in their order, less those
      # they hid (one always stays), less the nesting parent's (as the screen
      # leaves it out) and any secret; of those the model lets it hold
      # (list: { csv: [ ... ] }), those alone
      def csv_columns
        allowed = @config['list']['csv']
        listed = @list_config['list']['columns'].reject do |col|
          column = @list_config['columns'][col] || {}
          parent = @nesting.is_a?(Hash) && column['association'] && column['association']['model'] == @nesting['parent'] && !column['show_nested_column']
          parent || col == @nesting_parent_inverse_association_column || @model.vs_secret_columns.include?(col) || (allowed.is_a?(Array) && !allowed.include?(col))
        end
        preferences = scaffold_preferences
        order = Array(preferences['column_order']) & listed
        ordered = order + (listed - order)
        shown = ordered - Array(preferences['hidden_columns'])
        shown.empty? ? ordered : shown
      end

      def csv_label(col) = @list_config.dig('columns', col, 'label').presence || @model.human_attribute_name(col)

      # all of it, a batch at a time, in its order (offsets: the sort may be
      # anything), each batch's page caches anew; in one snapshot of the
      # database where it can be (repeatable read: no row twice or missed as
      # others write meanwhile)
      def csv_batches(query, limit)
        read = lambda do
          offset = 0
          loop do
            size = limit ? [ BATCH, limit - offset ].min : BATCH
            break if size <= 0
            records = query.offset(offset).limit(size).to_a
            break if records.empty?
            @records = records
            @query_ids = records.map(&:id)
            @count_maps = nil
            @association_page_ids = nil
            list_preload(records)
            yield records
            break if records.size < size
            offset += records.size
          end
        end
        if @model.connection.transaction_open?
          read.call
        else
          @model.transaction(isolation: :repeatable_read) do
            @model.connection.execute('SET TRANSACTION READ ONLY')
            read.call
          end
        end
      end

      # a row as RFC 4180 has it (written here: csv is no default gem since
      # Ruby 3.4): a field with a quote, a comma or a line break quoted, its
      # quotes doubled; lines end with CRLF
      def csv_line(values)
        values.map do |value|
          text = value.to_s
          text.match?(/[",\r\n]/) ? %("#{text.gsub('"', '""')}") : text
        end.join(',') + "\r\n"
      end

      # a cell as the list shows it, as text
      def csv_cell(col, cell)
        text = csv_text(col, cell)
        text.is_a?(String) && text.match?(FORMULA) && !text.match?(NUMBER) ? "'#{text}" : text
      end

      def csv_text(col, cell)
        return csv_scalar(cell) unless cell.is_a?(Hash)
        value = cell.key?('value') ? cell['value'] : cell[:value]
        return ActionController::Base.helpers.strip_tags(value.to_s).then { |text| CGI.unescapeHTML(text) } if cell['html_safe'] && value.is_a?(String)
        column = @list_config.dig('columns', col) || {}
        options = column['options'].is_a?(Hash) ? column['options'] : {}
        case column['ui'].to_s
        when 'file' then value.is_a?(Hash) ? value['filename'] : csv_scalar(value)
        when 'select' then csv_choice(options['select'], value)
        when 'checkbox' then value.nil? ? nil : !!value
        else
          if value.is_a?(Array)
            value.compact.map { |v| options['array_of'].to_s == 'select' ? csv_choice(options['select'], v) : csv_scalar(v) }.join(', ')
          elsif value.is_a?(Hash) && value.key?('from') && value.key?('exclusive') # (a range: Model.client_value)
            "#{value['from']} – #{value['to']}"
          else
            csv_scalar(value)
          end
        end
      end

      def csv_choice(select, value)
        label = case select
                when Hash then select[value] || select[value.to_s]
                when Array then select.find { |option| option.is_a?(Array) && option[0].to_s == value.to_s }&.last
                end
        label.nil? ? csv_scalar(value) : label.to_s
      end

      def csv_scalar(value)
        case value
        when nil then nil
        when ActiveSupport::TimeWithZone, Time, DateTime then value.in_time_zone(search_time_zone).strftime('%Y-%m-%d %H:%M:%S')
        when Date then value.iso8601
        when BigDecimal then value.to_s('F')
        when Hash, Array then value.to_json
        else value
        end
      end

      # the search the download had, in words for its audit entry (JSON: its
      # text and the columns searched)
      def csv_search_text
        searched = { 'text' => @searching['text'].presence, 'columns' => @searching['columns'].presence }.compact if @searching
        searched.present? ? searched.to_json : ''
      end
    end
  end
end
