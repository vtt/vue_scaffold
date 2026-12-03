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
      t.jsonb :settings                          # listed: a JSON editor
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    # Badges: default config (no vs_config), so the defaults themselves are
    # tested. Not audited: a file column still gets the gem's __vs_data__
    # (added when its config is built). And the other PostgreSQL types.
    enable_extension 'citext'
    enable_extension 'hstore'
    create_enum :badge_mood, %w[sad ok happy]
    create_table :badges, id: :uuid, default: -> { uuidv7 } do |t|
      t.string :name, null: false
      t.binary :image
      t.timestamptz :awarded_at        # a date-time
      t.enum :mood, enum_type: :badge_mood # a select of its values
      t.money :price                   # a decimal, 2 places
      t.citext :nickname               # text
      t.xml :citation                  # long text
      t.bit :flags, limit: 4           # exactly 4 0s and 1s
      t.bit_varying :code, limit: 8    # at most 8
      t.oid :ref                       # an integer
      t.integer :points
      t.virtual :double_points, type: :integer, as: 'points * 2', stored: true # generated: never written
      t.json :settings                 # left out by default (custom)
      t.hstore :extras
      t.tsvector :search_vector
      t.point :spot
      # limits from the schema (ColumnLimitsTest)
      t.string :short_code, limit: 10  # at most 10 characters
      t.decimal :weight, precision: 5, scale: 2 # -999.99 to 999.99
      t.integer :rank, limit: 2        # smallint
      # arrays of typed items
      t.date :days, array: true
      t.timestamptz :moments, array: true
      t.enum :moods, enum_type: :badge_mood, array: true
      t.inet :hosts, array: true
      # ranges
      t.int4range :ages
      t.numrange :amounts
      t.daterange :period
      t.tstzrange :window
      # database rules, no validations (DatabaseRefusalsTest)
      t.references :project, type: :uuid, foreign_key: true
      t.check_constraint 'points >= 0', name: 'badges_points_check'
      t.integer :lock_version, null: false, default: 0
    end
    add_index :badges, :name, unique: true
    # scaffold :private with no rules: site admins only, its files too (AttachmentApiTest)
    create_table :vaults, id: :uuid, default: -> { uuidv7 } do |t|
      t.string :name, null: false
      t.binary :document
      t.integer :lock_version, null: false, default: 0
    end
    execute 'ALTER TABLE badges ADD CONSTRAINT badges_window_excl EXCLUDE USING gist ("window" WITH &&)'
  end
end
