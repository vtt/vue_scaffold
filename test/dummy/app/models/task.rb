class Task < ApplicationRecord
  scaffold :auditing, :commenting
  belongs_to :project, optional: true, inverse_of: :tasks
  has_many :links, as: :target, inverse_of: :target, dependent: :destroy
  validates :name, presence: true, uniqueness: { scope: :project_id }

  def self.complete_authorized_for?(user, record = nil, options = {})
    (record || Task).authorized_for?(user, 'update', options)
  end

  def to_label = name

  def self.vs_config
    {
      menu: { name: 'work.tasks', parent: 'work', label: 'Tasks', icon: 'fa-list-check', order: 20 },
      actions: { complete: { batch: true, label: 'Complete', icon: 'fa-check', permission: 'update', type: 'member' } },
      list: { columns: [ :project, :name, :done, :priority, :due_at, :labels ] },
      create: { columns: [ :project, :name, :done, :priority, :due_at, :labels ] },
      columns: { project: { search_sql: 'projects.name', sort_sql: 'projects.name' } },
      search: { columns: [ :project, :name, :done, :priority, :due_at, :labels ], text: [ :name, :project ] }
    }
  end

  # Custom scaffold actions (run inside VueScaffold::Handler).
  module ScaffoldActions
    def action_complete
      records = @record ? [ @record ] : (params['_batch_'].is_a?(Array) ? params['_batch_'] : nil)
      return halt(:not_found) unless records
      errors = []
      records.each do |item|
        record = item.is_a?(Task) ? item : Task.find_by(id: item['id'])
        if record.nil? then errors << "#{I18n.t('scaffold.errors.not_found')}: #{item['label']}"
        elsif @model.complete_authorized_for?(@user, record) then record.update!(done: true)
        else errors << "#{I18n.t('scaffold.errors.unauthorized')}: #{item['label']}"
        end
      end
      @json['_refresh_'] = true
      @json['_message_'] = { label: I18n.t('scaffold.errors.batch'), text: errors.join('<br>') } if errors.any?
      respond(@json, :ok)
    end
  end
end
