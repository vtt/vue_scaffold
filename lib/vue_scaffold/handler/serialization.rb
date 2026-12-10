module VueScaffold
  class Handler
    # The built-in Export and Import actions of Serializable models (served
    # over HTTP by VueScaffold::SerializationController). Authorization ran in
    # prepare: the "serialize" / "deserialize" permission, on the row for a
    # row's export, for the model otherwise; the export includes the records
    # the user may serialize, each with its whole tree, and the import checks
    # the file's records (their trees come back as exported).
    #
    # An export streams the file while it reads the database. An import
    # keeps the upload on disk (VueScaffold::Serialization::Pending), asks
    # first when the file's schema differs from this database's, and runs as
    # a background job (VueScaffold::ImportJob) that reports to the user's
    # socket.
    module Serialization
      # one row, or the marked rows
      # (_background_, as the screens ask: made by a job, downloaded when
      # ready; else streamed as it is written, the request held till the end)
      def action_serialize
        ids = @record ? [ @record.id ] : Array(params['_batch_']).filter_map { |mark| mark['id'] if mark.respond_to?(:[]) }
        return halt(:not_found) if ids.empty?
        return serialization_queue({ 'ids' => ids.map(&:to_s) }, @record&.to_label) if params['_background_'].present?
        serialization_download(@model.unscoped.where(id: ids), @record&.to_label)
      end

      # every record of the list (under the parent row, in a nested list)
      def action_serialize_all
        return serialization_queue({ 'all' => true }, @nesting_parent_record&.to_label) if params['_background_'].present?
        scope = @nesting_parent_association ? @nesting_parent_record.public_send(@nesting_parent_association.name).unscope(:order) : @model.unscoped
        serialization_download(scope, @nesting_parent_record&.to_label)
      end

      # an export made in the background, once ready: its file, for whoever
      # asked for it (their browser opens the link its notice gives)
      def action_serialize_download
        token = params['_export_'].to_s
        return halt(:not_found) unless import_owner
        path = VueScaffold::Serialization::Exports.find(token, owner: import_owner, model: @model)
        return halt(:not_found) unless path
        respond({ '_file_' => { 'path' => path.to_s, 'filename' => VueScaffold::Serialization::Exports.meta(token).to_h['filename'] || "#{token}.vsdump" } }, :ok)
      end

      def action_deserialize = serialization_import(overwrite: false)
      def action_deserialize_overwrite = serialization_import(overwrite: true)

      private

      # the file, streamed by the controller (stream: called with something
      # taking lines, <<) once the key is known to be usable
      # the export's file name: the model's path, the row (or parent row), when
      def serialization_filename(label) = "#{[ @model.vs_path.tr('/', '-'), label.to_s.parameterize.presence, Time.now.strftime('%Y%m%d-%H%M%S') ].compact.join('-')}.vsdump"

      # The export, queued (VueScaffold::ExportJob): its progress and its
      # link come to the user's socket (a visitor: their session's stream);
      # which records: { 'ids' => [...] } or { 'all' => true } (under the
      # parent row of the nesting, in a nested list)
      def serialization_queue(which, label)
        VueScaffold::Serialization.encryption_key # (none, or too short: refused now, not in the job)
        return halt(:unauthorized) unless import_owner # (no user, no session: nobody to give it to)
        exports = VueScaffold::Serialization::Exports
        token = exports.create(owner: import_owner, model: @model, filename: serialization_filename(label))
        recipient = @current_user || @user || import_owner
        VueScaffold::Serialization::Pending.write_status(token, recipient, 'kind' => 'export', 'state' => 'queued', 'records' => 0, 'label' => VueScaffold.human_model_name(@model, count: 2))
        nesting = { 'parent' => @nesting_parent_model&.name, 'parent_id' => @nesting_parent_record&.id, 'association' => @nesting_parent_association&.name&.to_s } if @nesting_parent_record
        VueScaffold::ExportJob.perform_later(token, which.merge('user_id' => @user&.id&.to_s, 'current_user_id' => (@current_user || @user)&.id&.to_s, 'visitor' => (import_owner unless @user),
                                                               'model' => @model.name, 'action' => @action, 'locale' => I18n.locale.to_s, 'nesting' => nesting))
        @status = I18n.t('serialization.export_started')
        respond(@json.merge('_export_' => { 'id' => token, 'label' => VueScaffold.human_model_name(@model, count: 2) }), :ok) # (what it exports: shown beside its progress at once)
      rescue VueScaffold::Serialization::Error => e
        @json['_message_'] = { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.export_failure'), 'text' => "<p>#{ERB::Util.h(e.message)}</p>" }
        respond(@json, :unprocessable_entity)
      end

      def serialization_download(scope, label = nil)
        VueScaffold::Serialization.encryption_key # (none, or too short: refused before anything is sent)
        name = serialization_filename(label).delete_suffix('.vsdump')
        exporter = VueScaffold::Serialization::Exporter.new(@user)
        model = @model
        recipient = @current_user || @user
        stream = lambda do |out|
          exporter.each_line(model, scope) { |line| out << line }
        rescue VueScaffold::Serialization::Error => e
          # the file is under way (streamed): cut short, and the reason sent to
          # the user's browsers instead
          if recipient
            message = { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.export_failure'), 'text' => "<p>#{ERB::Util.h(e.message)}</p>" }
            VueScaffold::ScaffoldChannel.broadcast_to(recipient, { type: 'notice', message: message })
          end
          raise
        end
        respond({ '_download_' => { 'filename' => "#{name}.vsdump", 'stream' => stream } }, :ok)
      rescue VueScaffold::Serialization::Error => e
        @json['_message_'] = { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.export_failure'), 'text' => "<p>#{ERB::Util.h(e.message)}</p>" }
        respond(@json, :unprocessable_entity)
      end

      # who an upload belongs to: the user, or a visitor's session (an import
      # the Anonymous group may make)
      def import_owner = @user || VueScaffold::Live.visitor_key(VueScaffold::Live.session_id_of(@session))

      def serialization_import(overwrite:)
        pending = VueScaffold::Serialization::Pending
        token = params['_upload_'].to_s
        if token.present?
          # the answer to "the file's columns differ": cancel, or import the
          # file kept on the server (it isn't uploaded twice)
          return halt(:bad_request) unless token.match?(pending::TOKEN)
          return halt(:unauthorized) unless import_owner # (no user, no session: owns nothing)
          return (pending.cancel(token, import_owner); respond(@json, :ok)) if params['_cancel_'].present?
          return respond(@json.merge('_reupload_' => true), :ok) unless pending.find(token, user: import_owner, model: @model) # gone (expired, another server): the client sends it again
          return serialization_enqueue(token, overwrite)
        end
        file = Array(params['files']).first
        return halt(:bad_request) unless file.respond_to?(:read)
        return halt(:unauthorized) unless import_owner # (no user, no session: nobody to report to)
        token = pending.keep(file, user: import_owner, model: @model)
        unless params['_confirmed_'].present?
          # a schema changed since the export: say what that does, and import
          # only once the user confirms (reads the file's header and schema only)
          changes = begin
            VueScaffold::Serialization::Importer.new(@user).schema_changes(@model, pending.path(token))
          rescue VueScaffold::Serialization::Error
            [] # (a file that can't be read: the import says why)
          end
          return respond(@json.merge('_confirm_' => serialization_schema_prompt(changes).merge('upload' => token)), :ok) if changes.any?
        end
        serialization_enqueue(token, overwrite)
      end

      # the import, queued: its progress and result come to the user's socket
      def serialization_enqueue(token, overwrite)
        nesting = { 'parent' => @nesting_parent_model&.name, 'parent_id' => @nesting_parent_record&.id, 'association' => @nesting_parent_association&.name&.to_s } if @nesting_parent_record
        VueScaffold::Serialization::Pending.queued!(token)
        recipient = @current_user || @user || import_owner # (a visitor: their session)
        VueScaffold::Serialization::Pending.write_status(token, recipient, 'state' => 'queued', 'percent' => 0, 'records' => 0, 'label' => VueScaffold.human_model_name(@model, count: 2))
        VueScaffold::ImportJob.perform_later(token, { 'user_id' => @user&.id&.to_s, 'current_user_id' => (@current_user || @user)&.id&.to_s, 'visitor' => (import_owner unless @user), 'model' => @model.name,
                                                       'overwrite' => overwrite, 'locale' => I18n.locale.to_s, 'ip' => VueScaffold::Audit.data[:ip_address].to_s, 'nesting' => nesting })
        @status = I18n.t('serialization.import_started')
        respond(@json.merge('_import_' => { 'id' => token, 'label' => VueScaffold.human_model_name(@model, count: 2) }), :ok)
      end

      # the confirmation the client shows before importing a file whose
      # columns differ from this database's
      def serialization_schema_prompt(changes)
        h = ->(text) { ERB::Util.h(text) }
        items = changes.map do |change|
          lines = []
          lines << "<b>#{h.(change[:added].join(', '))}</b> — #{h.(I18n.t('serialization.schema_added'))}" if change[:added].any?
          lines << "<b>#{h.(change[:required].join(', '))}</b> — #{h.(I18n.t('serialization.schema_required'))}" if change[:required].any?
          lines << "<b>#{h.(change[:removed].join(', '))}</b> — #{h.(I18n.t('serialization.schema_removed'))}" if change[:removed].any?
          label = change[:model].is_a?(Class) ? VueScaffold.human_model_name(change[:model], count: 2) : change[:model].to_s
          "<li>#{h.(label)}<ul>#{lines.map { |l| "<li>#{l}</li>" }.join}</ul></li>"
        end
        { 'label' => I18n.t('serialization.schema_changed_title'), 'text' => "<p>#{h.(I18n.t('serialization.schema_changed'))}</p><ul>#{items.join}</ul>",
          'button' => I18n.t('serialization.schema_continue') }
      end
    end
  end
end
