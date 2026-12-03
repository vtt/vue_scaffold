# A file column on a model that is not audited (FileColumnsTest): it gets
# the gem's __vs_data__ column for its files' names, types and sizes.
class Badge < ApplicationRecord
  scaffold :public

  def to_label = name
end
