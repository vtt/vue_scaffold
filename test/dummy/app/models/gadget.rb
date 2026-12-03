# The column types with an input of their own, for the tests (public: no
# permissions to set up; audited and serializable: files in the trail, the
# recycle bin and exports).
class Gadget < ApplicationRecord
  scaffold :public, :auditing
  include VueScaffold::Serializable

  enum :status, { draft: 0, active: 1, retired: 2 }
  enum :size, { small: 's', large: 'l' }

  def to_label = name

  def self.vs_config
    all = [ :name, :status, :size, :estimate, :spent, :address, :network, :mac, :token, :website, :phone, :color, :contract, :photo, :settings ]
    {
      list: { columns: all },
      create: { columns: all },
      update: { columns: all },
      search: { columns: all, text: [ :name ] },
      columns: {
        estimate: { form_ui: :duration, search_ui: :duration },
        website: { options: { url: true } },
        phone: { options: { tel: true } },
        color: { options: { color: true } },
        contract: { options: { accept: '.pdf,image/*', max_size: 1.megabyte } },
        photo: { form_ui: :file, options: { accept: 'image/*' } }
      }
    }
  end
end
