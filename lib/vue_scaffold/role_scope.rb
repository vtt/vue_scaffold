# A signed-in user narrowed to the groups where their membership role is at
# least `role`: what those groups grant them, nothing from their other groups
# or from the Anonymous group (which carries no role). Asked only to decide
# what a menu or help page shows ("a manager in a group that may read
# translations"), never to authorize an action.
#
# Not a VueScaffold::User (is_a? is not delegated): the platform's models,
# whose rules accept users only, refuse it.
class VueScaffold::RoleScope < SimpleDelegator
  attr_reader :minimum_role

  def initialize(user, minimum_role)
    super(user)
    @minimum_role = Integer(minimum_role)
  end

  def admin = false
  def admin? = false
  def simulated_user = nil # (built from the user who decides: the simulated one)
  def group_ids(nested = false) = __getobj__.role_group_ids(minimum_role, nested)
  def grant_group_ids = group_ids
  def authorization_cache_key = "#{__getobj__.authorization_cache_key}/role#{minimum_role}"
  def site_permission?(_name) = false
end
