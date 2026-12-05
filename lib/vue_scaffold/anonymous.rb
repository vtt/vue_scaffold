# Who visitors are (nobody signed in) to the rules: a member of the built-in
# Anonymous group, and of nothing else (VueScaffold::Models::Group::
# ANONYMOUS_ID). Whatever site admins grant that group, visitors may do; with
# no grants, nothing. Signed-in users hold Anonymous's grants too, on top of
# their own groups' (User#group_ids).
#
# It is nobody: no id, no login, no record of its own, never the author or
# owner of anything (a rule comparing a record's user with it matches
# nothing), never a site admin.
class VueScaffold::Anonymous
  def id = nil
  def login = nil
  def name = I18n.t('security.texts.anonymous', default: 'Anonymous')
  def to_label = name
  def enabled = true
  def admin = false
  def admin? = false
  def immutable = false
  def simulated_user = nil
  def role = 0
  def anonymous? = true

  # a member of no group (rules about "the user's groups" match nothing)
  def group_ids(_nested = false) = []
  # the groups whose grants it holds: Anonymous's, while that group is enabled
  def grant_group_ids = VueScaffold::Group.anonymous_group_ids
  def managing_group_ids(_nested = false) = []
  def administered_group_ids(_nested = false) = []
  def subordinate_group_ids = []

  # cached rights: rebuilt whenever Anonymous or its grants change
  def authorization_cache_key = "anonymous/#{VueScaffold::Group.anonymous_version}"

  # a site-wide permission (dashboard, help) granted to Anonymous
  def site_permission?(name)
    ids = grant_group_ids
    return false if ids.empty?
    VueScaffold.cache_fetch('site_permission', name.to_s, authorization_cache_key) do
      VueScaffold::Permission.unscoped.where(enabled: true, permissible_self: true, name: name.to_s, item_type: nil, group_id: ids).exists?
    end
  end

  def ==(other) = other.is_a?(VueScaffold::Anonymous)
  alias eql? ==
  def hash = self.class.hash
end
