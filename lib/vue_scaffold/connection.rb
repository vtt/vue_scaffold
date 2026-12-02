# Authenticates a WebSocket once, at connect, from the HTTP session cookie.
#
#   module ApplicationCable
#     class Connection < ActionCable::Connection::Base
#       include VueScaffold::Connection
#     end
#   end
#
# The connection is identified by its session (current_user is an attribute),
# so a logout, a deleted session or a disabled user drops exactly the affected
# sockets (VueScaffold::Cable.disconnect_*).
# Request origins are checked by ActionCable (same origin by default in
# production; see config.action_cable.allowed_request_origins).
module VueScaffold::Connection
  extend ActiveSupport::Concern

  included do
    identified_by :session_id
    attr_accessor :current_user
  end

  attr_reader :session_record

  def connect
    @session_record = VueScaffold::Cable.session_record(cookies[VueScaffold::Cable.session_key]) || reject_unauthorized_connection
    # nil for a visitor who is not signed in: public models
    # (scaffold :public) work for them, the others answer 401 (login)
    self.current_user = VueScaffold::Cable.authenticate(@session_record)
    reject_unauthorized_connection if current_user.nil? && VueScaffold::Cable.signed_out?(@session_record)
    self.session_id = @session_record.session_id
    @last_activity_at = Time.now
  end

  # Time of the last command, for the server-side idle logout.
  def touch_activity! = (@last_activity_at = Time.now)
  def idle_seconds = (Time.now - (@last_activity_at || Time.now)).to_i
end
