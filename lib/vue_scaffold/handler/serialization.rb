module VueScaffold
  class Handler
    # The built-in Export and Import actions of Serializable models (served
    # over HTTP by VueScaffold::SerializationController). Authorization ran in
    # prepare: the "serialize" / "deserialize" permission, on the row for a
    # row's export, for the model otherwise; the export includes the records
    # the user may serialize, each with its whole tree, and the import checks
    # the file's records (their trees come back as exported).
    module Serialization
      # one row, or the marked rows
      def action_serialize
        ids = @record ? [ @record.id ] : Array(params['_batch_']).filter_map { |mark| mark['id'] if mark.respond_to?(:[]) }
        return halt(:not_found) if ids.empty?
        serialization_download(-> { @model.serialization_export(user: @user, scope: @model.unscoped.where(id: ids)) }, @record&.to_label)
      end

      # every record of the list (under the parent row, in a nested list)
      def action_serialize_all
        scope = @nesting_parent_association ? @nesting_parent_record.public_send(@nesting_parent_association.name).unscope(:order) : @model.unscoped
        serialization_download(-> { @model.serialization_export(user: @user, scope: scope) }, @nesting_parent_record&.to_label)
      end

      def action_deserialize = serialization_import(overwrite: false)
      def action_deserialize_overwrite = serialization_import(overwrite: true)

      private

      # Uploads waiting for a confirmation: in the gem's file cache directory
      # (config.attachment_cache_path; shared by the app's servers, so the
      # confirmation may reach any of them), else the app's tmp/. Each one
      # belongs to the user and model it was uploaded for; it stays
      # encrypted, as uploaded, and goes after the import, on cancel, or after
      # PENDING_TTL.
      def pending_upload_dir
        base = VueScaffold::Attachments.cache_dir || Rails.root.join('tmp', 'cache')
        base.join('imports').tap { |dir| FileUtils.mkdir_p(dir) }
      end

      def pending_upload_keep(file)
        dir = pending_upload_dir
        Dir.glob(dir.join('*')).each { |f| File.delete(f) if File.mtime(f) < Time.now - PENDING_TTL rescue nil } # (unanswered ones)
        token = SecureRandom.hex(16)
        source = file.respond_to?(:path) && file.path
        source ? FileUtils.cp(source, dir.join("#{token}.json")) : File.binwrite(dir.join("#{token}.json"), file.read)
        File.write(dir.join("#{token}.meta"), { 'user' => @user.try(:id).to_s, 'model' => @model.name }.to_json)
        token
      end

      def pending_upload_read(token)
        dir = pending_upload_dir
        meta = JSON.parse(File.read(dir.join("#{token}.meta"))) rescue nil
        return nil unless meta && meta['user'] == @user.try(:id).to_s && meta['model'] == @model.name # (someone else's, or another model's)
        return nil if File.mtime(dir.join("#{token}.json")) < Time.now - PENDING_TTL
        File.binread(dir.join("#{token}.json"))
      rescue SystemCallError
        nil
      end

      def pending_upload_delete(token)
        dir = pending_upload_dir
        meta = JSON.parse(File.read(dir.join("#{token}.meta"))) rescue nil
        return unless meta && meta['user'] == @user.try(:id).to_s
        [ "#{token}.json", "#{token}.meta" ].each { |name| File.delete(dir.join(name)) rescue nil }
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
          "<li>#{h.(VueScaffold.human_model_name(change[:model], count: 2))}<ul>#{lines.map { |l| "<li>#{l}</li>" }.join}</ul></li>"
        end
        { 'label' => I18n.t('serialization.schema_changed_title'), 'text' => "<p>#{h.(I18n.t('serialization.schema_changed'))}</p><ul>#{items.join}</ul>",
          'button' => I18n.t('serialization.schema_continue') }
      end

      def serialization_download(export, label = nil)
        json = export.call
        name = [ @model.vs_path.tr('/', '-'), label.to_s.parameterize.presence, Time.now.strftime('%Y%m%d-%H%M%S') ].compact.join('-')
        respond({ '_download_' => { 'filename' => "#{name}.json", 'data' => json } }, :ok)
      rescue VueScaffold::Serialization::Error => e # (no key, or too short a one)
        @json['_message_'] = { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.export_failure'), 'text' => "<p>#{ERB::Util.h(e.message)}</p>" }
        respond(@json, :unprocessable_entity)
      end

      PENDING_TTL = 3600 # seconds an upload waits for its confirmation

      def serialization_import(overwrite:)
        # the answer to "the file's columns differ": cancel, or import the
        # file kept on the server (it isn't uploaded twice)
        token = params['_upload_'].to_s
        if token.present?
          return halt(:bad_request) unless token.match?(/\A\h{32}\z/)
          return (pending_upload_delete(token); respond(@json, :ok)) if params['_cancel_'].present?
          data = pending_upload_read(token)
          return respond(@json.merge('_reupload_' => true), :ok) unless data # gone (expired, another server): the client sends it again
          pending_upload_delete(token)
          confirmed = true
        else
          file = Array(params['files']).first
          return halt(:bad_request) unless file.respond_to?(:read)
          data = file.read
          confirmed = params['_confirmed_'].present?
        end
        importer = VueScaffold::Serialization::Importer.new(@user, overwrite: overwrite) # (reads the file once for both)
        # a schema changed since the export: say what that does, keep the
        # file, and import only once the user confirms
        unless confirmed
          changes = begin
            importer.schema_changes(@model, data)
          rescue VueScaffold::Serialization::Error
            [] # (a file that can't be read: the import says why)
          end
          if changes.any?
            prompt = serialization_schema_prompt(changes).merge('upload' => pending_upload_keep(file))
            return respond(@json.merge('_confirm_' => prompt), :ok)
          end
        end
        result = importer.import(@model, data, parent: @nesting_parent_record, association: @nesting_parent_association)
        if result.ok?
          lines = result.counts.map do |name, c|
            label = (model = name.safe_constantize) ? VueScaffold.human_model_name(model, count: 2) : name
            "<li>#{ERB::Util.h(label)}: #{I18n.t('serialization.counts', created: c[:created], updated: c[:updated], skipped: c[:skipped])}</li>"
          end
          @status = I18n.t('serialization.success')
          @json['_message_'] = { 'css_class' => 'is-success', 'label' => I18n.t('serialization.success'), 'text' => "<ul>#{lines.join}</ul>" }
          @json['_refresh_'] = true
        else
          @json['_message_'] = { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.failure'),
                                 'text' => "<p>#{ERB::Util.h(I18n.t('serialization.nothing_changed'))}</p><ul>#{result.errors.first(50).map { |e| "<li>#{ERB::Util.h(e)}</li>" }.join}</ul>" }
        end
        respond(@json, :ok)
      end
    end
  end
end
