# The app's own models: projects and their tasks, with the gem's permissions.
class Project < ApplicationRecord
  scaffold :auditing, :commenting
  include VueScaffold::Serializable
  has_many :tasks, inverse_of: :project, dependent: :destroy
  has_many :links, as: :target, inverse_of: :target, dependent: :destroy
  validates :name, presence: true, uniqueness: true

  # importing tasks is a file upload (ProjectsController#import)
  def self.vs_http_actions = %w[import]

  def self.import_authorized_for?(user, record = nil, options = {})
    (record || Project).authorized_for?(user, 'update', options)
  end

  # a project's brief, a link the browser opens (ProjectsController#brief);
  # its raw dump (#raw) names no rule: site admins only
  def self.vs_download_actions = %w[brief raw]

  def self.brief_authorized_for?(user, record = nil, options = {})
    (record || Project).authorized_for?(user, 'read', options)
  end

  def to_label = name

  def self.vs_config
    {
      secrets: [ :api_key ],
      menu: [
        { name: 'work', label: 'Work', icon: 'fa-briefcase', order: 100 },
        { name: 'work.projects', parent: 'work', label: 'Projects', icon: 'fa-folder', order: 10 }
      ],
      actions: { import: { label: 'Import tasks', type: :member, icon: 'fa-upload', upload: true } },
      list: { columns: [ :name, :budget, :starts_on, :active, :tasks ] },
      show: { columns: [ :id, :name, :description, :budget, :starts_on, :active, :tasks ] },
      create: { columns: [ :name, :description, :budget, :starts_on, :active ] },
      batch: { columns: [ :active, :budget ] },
      columns: { tasks: { search_sql: 'tasks.name' }, brief: { options: { http: true } } }, # brief: a file on no screen, for the HTTP API
      search: { columns: [ :name, :description, :budget, :starts_on, :active ], optional_columns: [ :tasks ] }
    }
  end
end
