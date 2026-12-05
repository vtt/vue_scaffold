module VueScaffold::Commentable
  extend ActiveSupport::Concern
  included do
    has_many :notes, as: :commentable, class_name: 'VueScaffold::Comment', inverse_of: :commentable, dependent: :destroy
  end
end
