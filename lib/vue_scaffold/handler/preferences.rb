module VueScaffold
  class Handler
    # A person's display preferences for one scaffold, kept per model: the
    # list columns they hid and the order they dragged them into, from the
    # Columns menu. A user's
    # are in their record (data.preferences.<Model>), a visitor's in the
    # session. Saved without an audit entry or a new lock version, like the
    # theme: a display choice, not a change to the user. The person signed in
    # keeps their own (an admin simulating someone keeps their layout).
    module Preferences
      def action_preferences
        return halt(:method_not_allowed) unless @verb == 'PUT'
        return unauthorized if @model.respond_to?(:authorized_for?) && !@model.authorized_for?(@user, 'read')
        listed = filter_list_config['list']['columns'] # those this person sees
        # the recycle bin shares them, and adds Deleted at (ignored by the list)
        columns = @list_config.key?('recycle') && !listed.include?('deleted_at') ? listed + [ 'deleted_at' ] : listed
        preferences = saved_scaffold_preferences
        if params.key?('hidden_columns')
          hidden = Array(params['hidden_columns']).map(&:to_s).uniq & columns
          return halt(:bad_request) if (hidden & listed).size >= listed.size # one column of the list stays
          # none hidden: kept as such where the list hides some by default
          # (Show all columns, or the last one ticked on), else forgotten
          if hidden.empty? && default_hidden_columns.empty?
            preferences.delete('hidden_columns')
          else
            preferences['hidden_columns'] = hidden
          end
        end
        if params.key?('column_order') # the order they dragged the columns into (none: the screen's)
          order = Array(params['column_order']).map(&:to_s).uniq & columns
          order = [] if order == columns.first(order.size) # the screen's own order
          order.empty? ? preferences.delete('column_order') : preferences['column_order'] = order
        end
        save_scaffold_preferences(preferences)
        @json['_preferences_'] = scaffold_preferences
        respond(@json, :ok)
      end

      private

      # (an immutable user keeps them in the session, like a visitor: it has
      # no preferences of its own)
      def preferences_owner = [ @current_user || @user ].find { |u| VueScaffold.preferences_user?(u) }

      # what the person saved
      def saved_scaffold_preferences
        all = preferences_owner ? preferences_owner.data.to_h['preferences'] : session['preferences']
        (all.to_h[@model.name] || {}).to_h
      end

      # what's in force, sent with the list and followed by the recycle bin
      # and Download CSV: what they saved, and the list's default hidden
      # columns (list: { hidden: }) while they've chosen none
      def scaffold_preferences
        preferences = saved_scaffold_preferences
        return preferences if preferences.key?('hidden_columns')
        default = default_hidden_columns
        default.empty? ? preferences : preferences.merge('hidden_columns' => default)
      end

      # list: { hidden: }, of the columns this person's list has (those they
      # may read), none when that would leave none shown
      def default_hidden_columns
        listed = (@list_config || @config)['list']['columns']
        hidden = Array(@config.dig('list', 'hidden')) & listed
        hidden.size >= listed.size ? [] : hidden
      end

      def save_scaffold_preferences(preferences)
        if (owner = preferences_owner)
          data = owner.data.to_h.deep_dup
          all = (data['preferences'] ||= {})
          preferences.empty? ? all.delete(@model.name) : all[@model.name] = preferences
          VueScaffold.trusted_write { owner.update_columns(data: data) } # (the platform's)
        else
          all = session['preferences'].to_h.deep_dup
          preferences.empty? ? all.delete(@model.name) : all[@model.name] = preferences
          session['preferences'] = all
        end
      end
    end
  end
end
