# Who sees a menu entry or a help page (VueScaffold::Menu, VueScaffold::Help):
# a convenience, never a guard (actions authorize themselves).
#
# `access`:
#   0 (GRANTED)    the groups granted `read` on the entry (the Anonymous group
#                  for visitors); with no grants, site admins only
#   1 (SIGNED_IN)  any signed-in user, and those granted
#   2 (EVERYONE)   visitors as well
# `role` (a membership role) narrows it: signed-in users whose role is at
# least that, taken among the groups that give them the read (a grant on the
# entry, or the model's for a menu opening a model); at access 1 or 2, their
# highest role anywhere. Visitors have no role: an entry with a role is never
# theirs. Site admins see everything.
module VueScaffold::Visibility
  GRANTED = 0
  SIGNED_IN = 1
  EVERYONE = 2
  LEVELS = { GRANTED => :'menu.access.granted', SIGNED_IN => :'menu.access.signed_in', EVERYONE => :'menu.access.everyone' }.freeze
  SYMBOLS = { granted: GRANTED, signed_in: SIGNED_IN, everyone: EVERYONE }.freeze

  module_function

  # who decides: the user (the one an admin simulates), or the visitor's
  # identity; nil for nobody usable
  def viewer(user)
    user = VueScaffold.principal(user)
    return unless VueScaffold.principal?(user)
    user = user.simulated_user || user
    user if user.enabled
  end

  # at least `role` anywhere (no role asked: anyone)
  def role?(user, role) = role.to_i <= 0 || (user.is_a?(VueScaffold::User) && user.role.to_i >= role.to_i)

  # the user as the groups holding at least `role` see it (no role: the user
  # as is); nil for a visitor asked for a role
  def narrowed(user, role)
    return user if role.to_i <= 0
    VueScaffold::RoleScope.new(user, role) if user.is_a?(VueScaffold::User)
  end

  # by the entry's access level and role alone
  def open_to?(user, access, role)
    case access.to_i
    when EVERYONE then role?(user, role)
    when SIGNED_IN then user.is_a?(VueScaffold::User) && role?(user, role)
    else false
    end
  end

  # whether the viewer may open a model's screen (its action, the list by
  # default), as the groups holding the role see it: the rule of a menu
  # linking to the model, and of a help page about it
  def may_open?(user, model, action, role)
    method = "#{VueScaffold::Model.vs_action(action || 'index')}_authorized_for?"
    return false unless model.respond_to?(method, true)
    # the platform's models judge users only, by their own rules: the role, anywhere
    return model.send(method, user) && role?(user, role) if VueScaffold::NON_PERMISSIBLES.include?(model.name)
    scoped = narrowed(user, role)
    !scoped.nil? && model.send(method, scoped)
  end

  # by grants on the entry (read), from groups holding the role
  def granted?(user, record, role)
    scoped = narrowed(user, role)
    !scoped.nil? && record.authorized_for?(scoped, 'read')
  end

  # an access given as a symbol (:signed_in) or a number
  def level(value)
    return value if value.is_a?(Integer)
    SYMBOLS.fetch(value.to_s.to_sym) { Integer(value.to_s) }
  end
end
