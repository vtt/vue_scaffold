# Authorization

Groups, memberships and permissions; visitors (the Anonymous group); private and mixed models; delegation. Back to the [README](../README.md).

## Authorization

**Every scaffolded model uses authorization unless it says otherwise.** The
`scaffold` line chooses how:

| `scaffold ...` | Who may do what |
| --- | --- |
| (nothing) | the gem's groups and permissions: `VueScaffold::Authorizable` is included for you (see [The model](#the-model) below); visitors hold what the [Anonymous group](#visitors-the-anonymous-group) is granted |
| `:private` | the model itself: you define the rules, for apps with their own authorization (the gem's own models use it) |

```ruby
class Project < ApplicationRecord
  scaffold :auditing                 # the gem's permissions
end

class Announcement < ApplicationRecord
  scaffold :commenting               # visitors: as the Anonymous group is granted
end

class Ticket < ApplicationRecord
  scaffold :private, :auditing       # its own rules (below)
end
```

A model that ends up with no rules at all (`:private` with nothing defined)
is for **site admins only**: forgetting something closes a model, it never
opens it. (`scaffold :public` is gone: it raises an error naming the
[Anonymous group](#visitors-the-anonymous-group), which replaces it.)

### Visitors: the Anonymous group

Visitors (nobody signed in) are judged by a built-in group, **Anonymous**.
Whatever site admins grant it, visitors may do; with no grants, nothing. It
holds ordinary permissions, like any group: model-wide or on single records,
with `permissible_self` and `permissible_descendants`.

```ruby
anonymous = VueScaffold::Group.find(VueScaffold::Models::Group::ANONYMOUS_ID)
anonymous.permissions.create!(name: 'read', item_type: 'Announcement', permissible_self: true)  # every announcement, read only
anonymous.permissions.create!(name: 'read', item: directory, permissible_self: true,
                              permissible_descendants: true)                                    # one record and what's below it
```

- **It is a group like the others** for authorization: the screens, the audit
  trail, comments, the recycle bin (`recycle`, `recover`, `expunge`), export
  and import (`serialize`, `deserialize`) all follow its grants. No permission
  is off limits to it: a demo site may open a whole model to visitors.
- **Signed-in users hold its grants too**, on top of their own groups'.
  What visitors may do, everyone may do.
- **Site admins only** manage it and grant to it. Nobody, site admins
  included, deletes or renames it, gives it a parent or children, or makes
  anyone a member. The gem creates it on the first request, with its
  settings (`VueScaffold::Models::Configuration.seed!`, for `db/seeds.rb`).
  Its id is fixed, `00000000-0000-0000-0000-000000000001`, outside the range
  of generated ids, so it is the same group on every site: an export of
  Groups imports onto it.
- **Changes apply at once**: granting, revoking or disabling the group
  rebuilds everyone's cached rights, and open screens reload them.
- **The gem's own users, groups, memberships, permissions and sessions refuse
  visitors**, whatever Anonymous is granted.
- Visitors' changes are audited with their IP address and no operator (shown
  as **Anonymous**). Their comments have no author (see
  [Comments](audit.md#comments)), and an import they make reports to their
  own browser session only.
- **Visitors are anonymous, and see others anonymously.** They see what
  changed in the records they may read (their audit trail), never who
  changed it nor from where: no operator, IP address or location in Audits
  (its details and restore preview included), no created-by or updated-by
  on any record, no author on notes, and those columns can't be searched or
  sorted by. Signed-in
  users see them all. A model hides more from visitors with
  `def self.vs_visitor_hidden_columns = super + [ 'author' ]`.
- The socket accepts visitors; their menu shows what they may use plus a
  **Sign in** entry, and everything else answers them 401, which opens the
  login dialog. A session whose user has expired or been disabled is still
  asked to sign in again.
- On a site reachable from the internet, a grant to Anonymous opens to the
  internet: grant only what may be read and changed by anyone.

### Your own authorization (`scaffold :private`)

With `scaffold :private`, the gem's groups and permissions play no part: the
model answers the gem's questions itself. Use it for apps whose access rules
come from elsewhere (record owners, roles of their own, an external service).

The gem asks these questions (`permission` is a string: `'read'`, `'create'`,
`'update'`, `'delete'`, `'comment'`, `'recycle'`, `'recover'`, `'expunge'`,
or a [custom action's](actions.md#custom-actions) permission):

| Method | Asked for | Used by |
| --- | --- | --- |
| `self.authorized_query(user, permission = 'read', options = {})` | the records `user` may act on (a relation) | lists, counts, searches, other models' selects of this model, the visibility of its audit trail and comments |
| `self.authorized_for?(user, permission = 'read', options = {})` | whether to offer the action at all | the list, **New**, the menus |
| `#authorized_for?(user, permission = 'read', options = {})` | one record | show, edit, delete, comments on it, its name in other models' screens |
| `self.recycle_scope(user, audits, permission = 'recycle')` | the deleted records `user` may see, recover or expunge | the recycle bin (without it: admins only) |
| `self.authorized_column_for?(user, permission, column)` and `#authorized_column_for?` (optional) | one column | hiding columns, refusing their values |

```ruby
# Tickets belong to the user who opened them: owners see and handle their own,
# site admins everything, nobody else anything.
class Ticket < ApplicationRecord
  scaffold :private, :auditing, :commenting
  belongs_to :owner, class_name: 'VueScaffold::User'

  before_validation(on: :create) { self.owner ||= Thread.current[:current_user] }

  OWNER_PERMISSIONS = %w[read update delete comment recycle recover expunge].freeze

  # The tickets user may act on with permission.
  def self.authorized_query(user, permission = 'read', options = {})
    return none unless user.is_a?(VueScaffold::User) && user.enabled # a visitor: nothing
    return unscoped if user.admin?
    return unscoped if permission.to_s == 'create'
    OWNER_PERMISSIONS.include?(permission.to_s) ? unscoped.where(owner_id: user.id) : none
  end

  # Model level: signed-in users get the list and New (the list shows their own).
  def self.authorized_for?(user, permission = 'read', options = {})
    user.is_a?(VueScaffold::User) && user.enabled
  end

  # Record level: one ticket.
  def authorized_for?(user, permission = 'read', options = {})
    return false unless user.is_a?(VueScaffold::User) && user.enabled
    return true if user.admin? || permission.to_s == 'create'
    OWNER_PERMISSIONS.include?(permission.to_s) && owner_id == user.id
  end

  # The recycle bin: deleted tickets, by their last attributes.
  def self.recycle_scope(user, audits, permission = 'recycle')
    return audits.none unless user.is_a?(VueScaffold::User) && user.enabled
    return audits if user.admin?
    audits.where("audits.data -> 'attributes' ->> 'owner_id' = ?", user.id.to_s)
  end

  def to_label = subject
end
```

Things to keep in mind:

- `user` may be `nil`, or `VueScaffold.anonymous` (a visitor who is not
  signed in: no id, never an admin). Answer `none` / `false` unless the model
  should be open to visitors. `VueScaffold.principal(user)` turns `nil` into
  that identity, whose `grant_group_ids` are the Anonymous group's. Never
  compare a record's `user_id` with a visitor's (`nil == nil`).
- Site admins are not let through for you: return everything for
  `user.admin?` yourself, as above.
- The user an admin simulates arrives as `user.simulated_user`; the example
  ignores simulation (an admin then keeps admin rights).
- `#authorized_for?` is also asked about records that are not in the database
  yet: a new one (New) and one being recovered from the recycle bin. Decide by
  the record's attributes (`owner_id == user.id`), as the example does, not by
  looking it up (`authorized_query(...).exists?(id: id)` is false for them).
- For speed, `#authorized_for?` may receive `options[:constraints]`: the ids of
  the records being asked about together (a page, a cascade). A model with many
  rows can answer them with one query and cache the result.
- To use the gem's permissions on top of your own rules, include
  `VueScaffold::Authorizable` and override only what differs.

### Mixed authorization

Models open to visitors next to closed ones, or models with different
rules: neither side reaches past the other's rules.

- Deleting a record also deletes the audited records its associations take
  with it (`dependent:`, or a foreign key that cascades: see
  [the recycle bin](audit.md#audit-trail-and-recycle-bin)), so each of them
  must be the user's to delete (by their model's rules; a model without
  record rules, `:private`, answers for itself). Otherwise the delete is refused ("Deleting it would also
  delete ..."), naming the record only to whoever may read it (otherwise its
  model: "a Note"). The same goes for recovering from the recycle bin. This
  applies to every model. The grants on a record are the exception: they
  are part of it, so they go with it and come back with it whoever may
  delete and recover it (they grant nothing while it's gone, and come back
  as they were).
- A search through an association never matches associated records the user
  may not read, and a sort by one orders them as blanks; a count (and a sort
  by it) counts only the children they may read. Otherwise a search or a sort
  could reveal what they hold.
- An associated record's name, link and count show only to whoever may read
  it (a polymorphic one's screen too). A refused delete says "still used by
  other records" unless the user may list them. A comment's author shows to whoever signed in may
  read the comment (visitors: no author).
- A record can be put under (or moved to) only associated records the user
  may read.

### The model

- **Admins** (`users.admin = true`) are never restricted.
- **Users** belong to **groups** through **memberships**. A membership has a
  role: `0` member, `1` manager, `2` admin (a group admin, not to be
  confused with a site admin).
- **Groups** form a tree (`groups.parent_id`).
- **Permissions** belong to a group:

  | Column | Meaning |
  | --- | --- |
  | `name` | any name: the built-in `create`, `read`, `update`, `delete`, `recycle`, `recover`, `expunge` (see the recycle bin), or one of your own (see [Your own permissions](#your-own-permissions)) |
  | `item_type` | the model, e.g. `'Project'` |
  | `item_id` | one record, or `NULL` for the whole model |
  | `permissible_self` | applies to the record itself (or every record when model-wide) |
  | `permissible_descendants` | applies to the records **below** it, through `belongs_to` |
  | `enabled` | off = ignored |

An unticked flag on an explicit permission is a **deny** for its part: it
removes that access whatever another grant (of any of the user's groups)
would give, and a deny always wins. A permission with neither flag denies
both. This is how a record or a branch is blocked from what it would
inherit: `read` on every project with descendants, and `read` on project
*Secret* with neither flag, hides *Secret* and everything below it; with
only `permissible_self` ticked, *Secret* shows but its tasks don't.

**Descendants** are what make per-record grants practical. Given
`Task belongs_to :project`, a permission `read` on project *Apollo* with
`permissible_descendants: true` lets the group read every task of Apollo,
and anything further down that `belongs_to` a task, without separate grants.
`create` with descendants on Apollo lets the group create tasks *inside*
Apollo.

```ruby
group = VueScaffold::Group.create!(name: 'Apollo team')
group.permissions.create!(name: 'read',   item_type: 'Project', item_id: apollo.id, permissible_self: true, permissible_descendants: true)
group.permissions.create!(name: 'update', item_type: 'Project', item_id: apollo.id, permissible_self: false, permissible_descendants: true)
group.permissions.create!(name: 'create', item_type: 'Project', item_id: apollo.id, permissible_self: false, permissible_descendants: true)
VueScaffold::Membership.create!(group: group, user: alice)              # role 0: member
```

Alice can now see Apollo, and read, edit and create its tasks, but cannot
edit Apollo itself.

Admins manage all of this on the **Groups**, **Users**, **Memberships** and
**Permissions** screens.

### In your model

`VueScaffold::Authorizable` (included by `scaffold` unless `:private`) gives the model:

```ruby
Project.authorized_query(user, 'read')     # the records user may read (an ActiveRecord relation)
Project.authorized_for?(user, 'create')    # may user create any project?
project.authorized_for?(user, 'update')    # may user update this one?
```

The screen calls one class method per action:
`list_authorized_for?`, `show_authorized_for?`, `create_authorized_for?`,
`update_authorized_for?`, `delete_authorized_for?`, and
`<custom action>_authorized_for?`. All have the signature
`(user, record = nil, options = {})`. Called without a record, the method
decides whether the action is offered at all; called with a record, it
decides per row. Override any of them for your own rules:

```ruby
def self.delete_authorized_for?(user, record = nil, options = {})
  return false if record&.locked?
  super
end
```

To hide or protect single columns, override
`authorized_column_for?(user, permission, column)` (class and instance
methods). The instance method asks the class one by default, so a class rule
alone hides a column everywhere (lists, searches, sorting, Properties, the
recycle bin); an instance rule can only narrow it further, with `super`.
An association and its foreign key are one column to these rules: hiding
`project` hides `project_id` (and refuses writing it), and the other way
round.

A model without `Authorizable` answers these questions itself (`scaffold
:private`); one that defines no rules at all is for site admins only.

A tree, a model whose parent is its own model (`belongs_to :parent,
class_name: name`, by any key it names), passes grants down the same way: a
node granted for its descendants reaches its whole subtree at any depth, the
nodes and the records under them (one recursive query), and a new node may be
made under any node it reaches. A deny for a node's descendants cuts its whole
subtree off, as in parent chains (granted below it by one group, denied by
another: denied). Only the `parent` association makes a tree: another link to
the model itself (`belongs_to :template`) passes nothing down. A node is never
put under itself or one of its own descendants (refused on save).

To keep a `belongs_to` from carrying permissions down from a parent, list the
parent model in `SKIP_AUTHORIZATIONS = [ Owner ]` on the child.

### Records pointing at users or groups

Grants are opt-in, and nothing is implied. A parent's grants reach its
children through a `belongs_to`, but the platform's own models (users,
groups, memberships, permissions) pass nothing down. A record with
`belongs_to :assignee, class_name: 'VueScaffold::User'` or `belongs_to
:group` gets no access from that link: not for the user it names, not for
the members or managers of the group. Its model's grants decide, as for any
record. (Otherwise the rules for managing users, such as who may see a
user's profile or create users, would decide who sees tickets.)

When the link should give access, the model says so, by adding its rule
to the grants (`super`). Two common ones:

**Assigned to me.** Users read and update the tickets assigned to them:

```ruby
class Ticket < ApplicationRecord
  scaffold :auditing
  belongs_to :assignee, class_name: 'VueScaffold::User', optional: true

  ASSIGNEE_PERMISSIONS = %w[read update].freeze

  # the grants, plus the tickets assigned to the user
  def self.authorized_query(user, permission = 'read', options = {})
    query = super
    return query unless ASSIGNEE_PERMISSIONS.include?(permission.to_s) && user.is_a?(VueScaffold::User) && user.enabled
    mine = unscoped.where(assignee_id: (user.simulated_user || user).id)
    VueScaffold.denied_query?(query) ? mine : query.or(mine)
  end
end
```

**Members of its group.** Members of a document's group read it:

```ruby
class Document < ApplicationRecord
  scaffold :auditing
  belongs_to :group, class_name: 'VueScaffold::Group'

  # the grants, plus reading the documents of the user's groups
  def self.authorized_query(user, permission = 'read', options = {})
    query = super
    return query unless permission.to_s == 'read' && user.is_a?(VueScaffold::User) && user.enabled
    ours = unscoped.where(group_id: (user.simulated_user || user).group_ids)
    VueScaffold.denied_query?(query) ? ours : query.or(ours)
  end
end
```

- The record, the list and the audit trail all follow `authorized_query`;
  writes are checked against it too (see Every write is checked).
- Moving a record to another user or group is creating it there, which
  needs a `create` grant on the model: an assignee can't hand a ticket to
  someone else unless granted that.
- `group_ids` are the user's enabled memberships in enabled groups;
  `group_ids(true)` adds the groups below them.
- Visitors aren't users: these rules give them nothing. The recycle bin
  follows the grants only; a model can widen it with its own
  `recycle_scope`.

### Your own permissions

A permission is just a name. You can grant any name and check it the same
way as the built-in ones. Everything above applies unchanged: per model or
per record, self and descendants, deny entries, delegation, admins never
restricted.

The built-in names:

| Name | Allows |
| --- | --- |
| `create`, `read`, `update`, `delete` | the standard screens: New, list and Properties, Edit, Delete |
| `recycle`, `recover`, `expunge` | the recycle bin: see deleted records, restore them, remove them for good |
| `serialize` | export records with everything below them (see [Export and import](audit.md#export-and-import)) |
| `deserialize` | import (restore) them |
| `comment` | add comments to a record, and replies to its comments (see [Comments](audit.md#comments)); on the gem's own users, groups, memberships and permissions, `update` decides instead |
| `dashboard`, `help` | site-wide, for no model or record: see the dashboard (and its status report), and the help pages and Help button. Site admins hold both; nobody else until a group is given them |

A name is either global or a model's own:

- **Global**: the built-in names and the app's own in `config.permissions`.
  Offered on the Permissions screen for any grant.
- **A model's own**: declared in its `vs_config` (`permissions: %w[archive]`),
  and any name its custom actions declare (`permission: 'archive'`) that
  isn't global. Offered once that model, or a model above it, is chosen
  (a grant on a project, with descendants, reaches its tasks), and refused
  on any other model or with no model. Several models may declare the same
  name. A model declaring a global name stops the app at boot, naming it.

The Permissions screen shows each name by its label: the translation
`security.permission_names.<name>` (the gem translates its built-in ones),
else the name humanized (`mail_read`: "Mail read"). Translate your own where
humanizing falls short:

```yaml
en:
  security:
    permission_names:
      mail_sendas: "Mail send-as"
```

Say projects can be archived, and only some people may do it:

```ruby
# 1. Declare the name: on the model it's for (offered with Project, and
#    with the models above it)...
class Project < ApplicationRecord
  def self.vs_config = { permissions: %w[archive], ... }
end

# ...or for every model
VueScaffold.configure do |config|
  config.permissions = %w[archive]
end
```

```ruby
# 2. Grant it, like any permission: here on one project and everything below it
group.permissions.create!(name: 'archive', item_type: 'Project', item_id: apollo.id,
                          permissible_self: true, permissible_descendants: true)
```

```ruby
# 3. Check it wherever it matters
project.authorized_for?(user, 'archive')            # this project?
Project.authorized_for?(user, 'archive')            # any project at all?
Project.authorized_query(user, 'archive')           # the projects user may archive
```

For a context-menu action, declaring `permission: 'archive'` is enough: the
action is offered to users who hold the permission somewhere, and enabled on
the rows they hold it for. No `archive_authorized_for?` is needed (see
[Custom actions](actions.md#custom-actions)):

```ruby
actions: {
  archive: { type: :member, batch: true, permission: 'archive', label: 'Archive', icon: 'fa-archive' }
}
```

Define `archive_authorized_for?` yourself when the rule is more than the
permission, for example "may archive, and the project is finished". Your
method replaces the default:

```ruby
def self.archive_authorized_for?(user, record = nil, options = {})
  return false if record && !record.finished?
  (record || self).authorized_for?(user, 'archive', options)
end
```

### Delegation

Group **managers** manage the memberships of their groups and every subgroup:

- add existing users, or create new users while adding them;
- give the member or manager role, never admin;
- change or remove memberships, except those of group admins;
- move a membership only between groups they manage;
- edit the users of those groups (reset a password, change an email, ...),
  except site admins and anyone who is a group admin in any group;
- edit and delete users who belong to no group;
- see deleted users in the recycle bin (never immutable users) and recover
  them, never site admins or immutable users. A recovered user comes back in
  no group: its memberships stay in the memberships' recycle bin. Only site
  admins expunge users;
- see the deleted memberships of those groups in the recycle bin (never
  immutable users'), recover them as they could add them, and expunge them
  as they could remove them.

Group **admins** can do all of that, give any role (admin included), and also:

- create child groups under their groups, at any depth, and edit or delete
  them;
- grant those child groups permissions, never more than the parent group
  holds;
- see, recover and expunge in the recycle bin the deleted groups that were
  below theirs, and the deleted permissions of those groups. Recovering a
  group brings back its subtree only when everything in it (memberships,
  permissions) is theirs to recover; a permission comes back only when the
  parent group still covers it.

Editing a user means being able to sign in as them (a password reset), so a
group manager or admin edits a user only when they cover all of that user's
manager and admin rights: each of the user's manager memberships in a group
they manage, and each admin membership in a group they administer. Nobody but
a site admin edits a site admin.

> **Group managers and admins are highly privileged.** A user's plain
> memberships of other groups do not stop a manager or admin of one of their
> groups from editing them. So by resetting a member's password, a manager can
> sign in as that member and use every permission the member holds, in any
> group. Give the manager and admin roles only to people trusted with all the
> access of the users in their groups. The Role field in the membership and
> Add user forms says so (`security.texts.role_scope`, translatable).

Menus and help pages can require a role; see
[Who sees menus and help pages](#who-sees-menus-and-help-pages).

Two further rules:

- When a group loses a permission (deleted, disabled or narrowed, or a deny
  added), permissions it no longer covers are disabled all the way down its
  child groups.
- Group admins can't change the permissions of the groups they administer
  themselves, only of child groups below them.
- Grants deleted while their parent group covered them (with their record,
  their group, or alone) are turned off when recovered if it no longer
  does, whoever recovers them. Grants never covered (a site admin's beyond
  the parent) come back as they were.

Admins are not restricted by any of this, and their grants are left alone.
A site admin who saves a permission beyond what the parent group holds is
warned (it is saved), since the managers and admins of the groups above
manage the group's memberships and so can join it and use the grant; the
Permissions list marks every such grant (its name in amber, saying which
parent it exceeds); `bin/rails
vue_scaffold:delegation:check` lists them too. "Beyond" is about reach: a
child group may hold `read` on one record while its parent holds `read` on
every record of the model, not the other way round. A parent that holds
`read` on every project but denies one of them doesn't cover `read` on every
project below it: the child would read the denied one.

The cap is on what a group admin grants **by hand**. Code of the app that
has checked the user itself and then grants on their behalf, inside
`VueScaffold.trusted_write`, isn't capped, like code outside requests (the
console, seeds, jobs). That lets an app hand out grants a group admin may
never give themselves, through an action whose rule decides who may run it:
say, a "Create mailbox group" action that the admins of a domain's group may
run for that domain's mailboxes, making each mailbox's group below theirs
with the mailbox's read and send rights, which their own group doesn't hold
(so they can't grant those by hand, nor read every mailbox themselves):

```ruby
def self.create_mailbox_group_authorized_for?(user, record = nil, options = {})
  VueScaffold.admin_user?(user) || ... # the admins of the record's domain group
end

def action_create_mailbox_group
  return unauthorized unless @model.create_mailbox_group_authorized_for?(@user, @record)
  VueScaffold.trusted_write { @record.create_group! } # (beyond what their group holds: the action's to give)
  respond(@json, :ok)
end
```

Check the user before the block, for each record a batch marks: inside it,
neither the write checks below nor the cap apply. Those grants stay as
they are when the parent group's permissions change, as a site admin's
beyond the parent do (they were never covered).

### Every write is checked

The rules above apply to **every record a request writes**, not only through
the scaffold's forms. Whatever saves or deletes a scaffolded record (a form,
a batch, a custom action, a column hook, a `before_` or around callback),
the gem checks it for the person signed in, right before the row is
written, so what `before_` callbacks changed is checked too. Once the row is
written, its `after_` callbacks (`after_create`, `after_update`,
`after_save`, `after_destroy`, `after_commit`) are the system's: what they
write (an `after_create` making the record's group, a counter) isn't
checked. Two exceptions: children a save stores with it (`has_many` /
`has_one` autosave, nested attributes) carry what the user gave and are
checked as theirs, though Rails saves them in `after_` callbacks; and the
records a delete takes with it (`dependent: :destroy`) go with it.
`update_columns`, `update_column` and `delete` are checked like an update
and a destroy:

| Write | Allowed when the user |
| --- | --- |
| create | may create the record where it is placed, and may write each column it sets |
| update | may update the record as it was (the stored row) and as it will be (a new parent is like creating it there), and may write each column that changes |
| delete | may delete it; records its associations delete with it (`dependent: :destroy`) go with it |

A refused write raises `VueScaffold::WriteRefused` and rolls back what the
action wrote. The scaffold answers 403, and a batch skips that row and saves
the others. A custom action that declares a permission (`actions: { publish:
{ permission: 'publish' } }`) may change its own model's records where the
user holds that permission. An import writes the file's records with
`deserialize`, and the trees below them as exported (the file is encrypted
and signed: see Export and import in audit.md). Site admins
are not restricted. Code outside requests (the console, jobs, seeds, rake
tasks) is not checked.

So `after_` callbacks need nothing special. Code that writes, before a row
or in an action, something no user makes (a counter, a sync timestamp, a
group an action sets up after checking the user) goes inside
`VueScaffold.trusted_write`, or into an `after_` callback. A trusted write
is past the delegation cap too: the permissions it grants may exceed the
parent group's (see [Delegation](#delegation)):

```ruby
def action_publish
  @record.update!(published: true)                                   # checked: the user's write
  VueScaffold.trusted_write { Statistic.find_by!(project: @record).increment!(:publications) }
  respond(@json, :ok)
end
```

Actions run in a transaction that rolls back on a refused write, and
`after_commit` callbacks wait for it to commit. An action that undoes part
of its own work uses a savepoint: `transaction(requires_new: true) do ...
raise ActiveRecord::Rollback end` (a plain nested `transaction` joins the
action's and its Rollback is ignored, as everywhere in Rails).

Requests only set **the form's own fields**: its columns (a `belongs_to` as
its foreign key and type) and the attributes it lists (a password). Other
parameters are ignored.

**A link takes only what its select offers.** A `belongs_to` a create,
update or batch update sets or changes must name a record the form's select
would offer that person: one they may read (the model's rules, its
`vs_select_scope`; a polymorphic one's of a type the association declares),
or a parent that lets them create there (a grant on its descendants).
Otherwise the field says "is not included in the list" (406), the same for a
record that doesn't exist and one they can't see. Placement asks only that
*one* of a record's parents allow it, so without this a request could slip
a second link to a record the person can't see in beside an allowed one: a
link with two parents put in another team's view, a DNS zone placed at a
provider account the person can't read. Not asked: a link left as it is (one
that went out of their reach meanwhile stays), the nested list's own parent,
and, under a model-wide `create` grant (which places a record anywhere), its
links to parents; its links to users and groups still are. Site admins pick
anything. Association writers (`group_ids=`, `notes=`) are
never called, because Rails writes them at once with SQL the checks above
can't see. `update_all`, `delete_all`, bulk inserts, counters
(`increment!`, `decrement!`, `update_counters`) and `touch` aren't checked
either: keep them to code you trust.

In your own controllers (on a base controller with
`VueScaffold::RequestContext`) writes are judged as the person signed in;
with `VueScaffold::ApiAuthentication`, as the token's user. A refused write
answers 403. An action that makes several writes wraps them in a
transaction (`ActiveRecord::Base.transaction do ... end`), so a refused one
undoes the others; the scaffold's own actions do this already.

### Who sees menus and help pages

Menu entries and help pages are a convenience, never a guard: hiding an
entry protects nothing, and every screen and action checks its own
authorization (a custom action can require its own
[permission](#your-own-permissions)). Site admins see everything.

- **An entry that opens a model** (its list, or one of its actions) shows to
  whoever the model allows (`list_authorized_for?`, or the action's own
  rule). A parent entry shows, without a link, when one of its children
  does.
- **Any other entry** (the dashboard, a path, a web address) and **every help
  page** show by their `access` level:

  | `access` | Who |
  | --- | --- |
  | `0` granted (the default) | the groups granted `read` on the entry; with no grants, site admins only |
  | `1` signed in | every signed-in user |
  | `2` everyone | visitors as well |

  An entry that opens a model ignores `access`: the model decides.
- **Grants on the entry add to that**, for every kind of entry: a group
  granted `read` on a menu entry or help page (or on a parent entry, with
  `permissible_descendants`) sees it, even an entry for a model they can't
  list (the screen still refuses them). The Anonymous group's grants show
  entries to visitors and everyone.
- **`role` narrows it**: the user's membership role must be at least that
  role in a group that gives them the read: the model's grants for an entry
  that opens a model, the grants on the entry otherwise. Being a manager of
  some other group doesn't count, and the Anonymous group's grants carry no
  role. At `access` 1 or 2, the user's highest role in any active group
  counts. Visitors have no role, so an entry with a role never shows to
  them. (The gem's users, groups, memberships, permissions and sessions have
  rules of their own; for their entries, the highest role anywhere counts.)
- Help pages also need the site-wide `help` permission (the Help button); for
  visitors, granted to the Anonymous group.

```ruby
VueScaffold::Menu.create!(name: 'news', label: 'News', link: '/news', access: VueScaffold::Visibility::EVERYONE)
VueScaffold::Menu.create!(name: 'reports', label: 'Reports', link: '/reports',
                          access: VueScaffold::Visibility::SIGNED_IN, role: VueScaffold::Membership::MANAGER)
# Download YAML file: managers of a group whose grants allow the download
VueScaffold::Menu.find_by(name: 'maintenance.i18n.translations.download').update!(role: VueScaffold::Membership::MANAGER)
```

### Simulating a user

Admins can **Simulate user** (Users screen, Security menu) to see the
gem's screens exactly as that user does. Logging out of the simulation
returns to the admin's own session.

It applies to the gem's own screens and requests (the scaffold, its
attachments and exports). Your app's own controllers see the admin,
themselves, while they simulate: `current_user.simulated_user` stays nil
and the rules judge the admin. A controller that should act as the
simulated user opts in:

```ruby
class ReportsController < ApplicationController
  include VueScaffold::Authentication
  self.vs_simulation = true   # current_user.simulated_user: the user simulated
end
```
