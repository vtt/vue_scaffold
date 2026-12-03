# A model with no rules of its own (scaffold :private, nothing defined): site
# admins only, its file column included (AttachmentApiTest).
class Vault < ApplicationRecord
  scaffold :private

  def to_label = name
end
