# A small dataset on the dummy app: a site admin, two projects with a task
# each (and the admin's note on Apollo), and for each project a team under "Projects: Administrators" that
# reads the project and handles what belongs to it (the gem's permissions,
# self/descendants). The member is in Apollo's team.
module GemData
  PASSWORD = 'Gem-tests-pass-1'.freeze

  Built = Struct.new(:admin, :member, :records, keyword_init: true) do
    def [](key) = records.fetch(key)
  end

  def self.user(login, admin: false) = VueScaffold::User.create!(login: login, name: login.capitalize, email: "#{login}@example.org", password: PASSWORD, admin: admin, enabled: true)

  # read the project and below it; create/update/delete/recycle/recover/expunge below it only
  def self.team(top, project)
    group = VueScaffold::Group.create!(name: "Projects: #{project.name}", parent: top, enabled: true)
    group.permissions.create!(name: 'read', item: project, permissible_self: true, permissible_descendants: true, enabled: true)
    %w[create update delete recycle recover expunge].each do |name|
      group.permissions.create!(name: name, item: project, permissible_self: false, permissible_descendants: true, enabled: true)
    end
    group
  end

  def self.build
    r = {}
    admin = user('admin', admin: true)
    r[:project] = Project.create!(name: 'Apollo')
    r[:other_project] = Project.create!(name: 'Gemini')
    r[:task] = Task.create!(project: r[:project], name: 'Launch', priority: 1, labels: [ 'urgent' ])
    r[:other_task] = Task.create!(project: r[:other_project], name: 'Orbit')
    r[:comment] = VueScaffold::Comment.create!(user: admin, commentable: r[:project], text: 'Kick-off notes')
    r[:top] = VueScaffold::Group.create!(name: 'Projects: Administrators', enabled: true)
    r[:group] = team(r[:top], r[:project])
    r[:other_group] = team(r[:top], r[:other_project])
    member = user('member')
    r[:membership] = VueScaffold::Membership.create!(user: member, group: r[:group], enabled: true)
    Built.new(admin: admin, member: member.reload, records: r)
  end
end
