# The dummy app's own tables: projects and their tasks, with a column of
# every kind the scaffold handles (text, integer, date, date-time, boolean,
# array, a file) and a secret. A task may have no project (a model-wide grant places it).
# Links: a polymorphic child of either.
class CreateProjects < ActiveRecord::Migration[8.1]
  def change
    uuidv7 = VueScaffold::AuditPartitions.uuidv7_sql(connection)
    create_table :projects, id: :uuid, default: -> { uuidv7 } do |t|
      t.string :name, null: false, index: { unique: true }
      t.text :description
      t.integer :budget
      t.date :starts_on
      t.boolean :active, null: false, default: true
      t.string :api_key # a secret: kept out of the audit trail
      t.binary :brief   # a file, on no screen: the HTTP API's (AttachmentApiTest)
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    create_table :tasks, id: :uuid, default: -> { uuidv7 } do |t|
      t.references :project, type: :uuid, foreign_key: true
      t.string :name, null: false
      t.boolean :done, null: false, default: false
      t.integer :priority
      t.datetime :due_at
      t.string :labels, array: true, null: false, default: []
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    add_index :tasks, [ :project_id, :name ], unique: true
    # two polymorphic parents, each declared by its own models (a project's
    # or a task's links; a badge holding them): PolymorphicTypesTest
    create_table :links, id: :uuid, default: -> { uuidv7 } do |t|
      t.references :target, type: :uuid, polymorphic: true, null: false
      t.references :holder, type: :uuid, polymorphic: true
      t.string :name, null: false
      t.timestamps
    end
  end
end
