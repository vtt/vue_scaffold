# A child with two polymorphic parents (PolymorphicTypesTest): its target a
# project or a task (rules passed down from either), its holder a badge.
class Link < ApplicationRecord
  scaffold
  belongs_to :target, polymorphic: true, inverse_of: :links
  belongs_to :holder, polymorphic: true, optional: true, inverse_of: :links
  validates :name, presence: true

  def to_label = name

  def self.vs_config
    {
      list: { columns: [ :target, :holder, :name ] },
      create: { columns: [ :target, :holder, :name ] },
      update: { columns: [ :target, :holder, :name ] }
    }
  end
end
