# The column types with an input of their own, for the tests (public: no
# permissions to set up).
class Gadget < ApplicationRecord
  scaffold :public

  enum :status, { draft: 0, active: 1, retired: 2 }
  enum :size, { small: 's', large: 'l' }

  def to_label = name

  def self.vs_config
    all = [ :name, :status, :size, :estimate, :spent, :address, :network, :mac, :token, :website, :phone, :color ]
    {
      list: { columns: all },
      create: { columns: all },
      update: { columns: all },
      search: { columns: all, text: [ :name ] },
      columns: {
        estimate: { form_ui: :duration, search_ui: :duration },
        website: { options: { url: true } },
        phone: { options: { tel: true } },
        color: { options: { color: true } }
      }
    }
  end
end
