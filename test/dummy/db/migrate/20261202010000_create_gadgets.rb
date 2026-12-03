# Gadgets: the column types with an input of their own (enums, durations,
# network addresses, UUIDs, web addresses, phone numbers, colors, files).
class CreateGadgets < ActiveRecord::Migration[8.1]
  def change
    uuidv7 = VueScaffold::AuditPartitions.uuidv7_sql(connection)
    create_table :gadgets, id: :uuid, default: -> { uuidv7 } do |t|
      t.string :name, null: false
      t.integer :status, null: false, default: 0 # enum (integer)
      t.string :size                             # enum (string)
      t.integer :estimate                        # seconds (form_ui :duration)
      t.interval :spent
      t.inet :address
      t.cidr :network
      t.macaddr :mac
      t.uuid :token
      t.string :website                          # options url
      t.string :phone                            # options tel
      t.string :color                            # options color
      t.binary :contract                         # a file (bytea); its name, type and size in __vs_data__
      t.text :photo                              # a file in base64 (form_ui :file)
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    # not audited: a file column still gets the gem's __vs_data__ (added when its config is built)
    create_table :badges, id: :uuid, default: -> { uuidv7 } do |t|
      t.string :name, null: false
      t.binary :image
      t.integer :lock_version, null: false, default: 0
    end
  end
end
