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

      def serialization_download(export, label = nil)
        json = export.call
        name = [ @model.vs_path.tr('/', '-'), label.to_s.parameterize.presence, Time.now.strftime('%Y%m%d-%H%M%S') ].compact.join('-')
        respond({ '_download_' => { 'filename' => "#{name}.json", 'data' => json } }, :ok)
      rescue VueScaffold::Serialization::Error => e # (no key, or too short a one)
        @json['_message_'] = { 'css_class' => 'is-danger', 'label' => I18n.t('serialization.export_failure'), 'text' => "<p>#{ERB::Util.h(e.message)}</p>" }
        respond(@json, :unprocessable_entity)
      end

      def serialization_import(overwrite:)
        file = Array(params['files']).first
        return halt(:bad_request) unless file.respond_to?(:read)
        result = @model.serialization_import(file.read, user: @user, overwrite: overwrite, parent: @nesting_parent_record, association: @nesting_parent_association)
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
