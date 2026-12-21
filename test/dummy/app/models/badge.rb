# A file column on a model that is not audited (FileColumnsTest): it gets
# the gem's __vs_data__ column for its files' names, types and sizes.
class Badge < ApplicationRecord
  scaffold
  has_many :links, as: :holder, inverse_of: :holder, dependent: :nullify

  def to_label = name
end
