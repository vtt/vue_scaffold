module VueScaffold
  class Handler
    # A person's display preferences for one scaffold, kept per model: the
    # list columns they hid from the column header's context menu. A user's
    # are in their record (data.preferences.<Model>), a visitor's in the
    # session. Saved without an audit entry or a new lock version, like the
    # theme: a display choice, not a change to the user. The person signed in
    # keeps their own (an admin simulating someone keeps their layout).
    module Preferences
      def action_preferences
        return halt(:method_not_allowed) unless @verb == 'PUT'
        return unauthorized if @model.respond_to?(:authorized_for?) && !@model.authorized_for?(@user, 'read')
        columns = filter_list_config['list']['columns'] # those this person sees
        hidden = Array(params['hidden_columns']).map(&:to_s).uniq & columns
        return halt(:bad_request) if hidden.size >= columns.size # one column stays
        preferences = scaffold_preferences.merge('hidden_columns' => hidden)
        preferences.delete('hidden_columns') if hidden.empty?
        save_scaffold_preferences(preferences)
        @json['_preferences_'] = preferences
        respond(@json, :ok)
      end

      private

      def preferences_owner = @current_user || @user

      def scaffold_preferences
        all = preferences_owner ? preferences_owner.data.to_h['preferences'] : session['preferences']
        (all.to_h[@model.name] || {}).to_h
      end

      def save_scaffold_preferences(preferences)
        if (owner = preferences_owner)
          data = owner.data.to_h.deep_dup
          all = (data['preferences'] ||= {})
          preferences.empty? ? all.delete(@model.name) : all[@model.name] = preferences
          owner.update_columns(data: data)
        else
          all = session['preferences'].to_h.deep_dup
          preferences.empty? ? all.delete(@model.name) : all[@model.name] = preferences
          session['preferences'] = all
        end
      end
    end
  end
end
