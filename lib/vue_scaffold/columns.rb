module VueScaffold
  # Column values shared by every scaffolded model; mixed into the handler.
  module Columns
    # Notes (scaffold :commenting): how many the user may read; a link
    # (opening them nested under the row) when there are some, or when the
    # user may add one (permission "comment" on the record).
    def notes_column(record, config)
      @notes_counts ||= VueScaffold::Comment.authorized_query(@user).where(commentable_type: @model.polymorphic_name, commentable_id: @query_ids || [ record.id ])
                                 .group(:commentable_id).count
      count = @notes_counts[record.id] || 0
      link = count.positive? || (record.respond_to?(:authorized_for?) ? record.authorized_for?(@user, 'comment', constraints: @query_ids) : true)
      { 'style' => nil, 'value' => count, 'link' => link }
    end
  end
end
