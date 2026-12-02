class ApplicationController < ActionController::Base
  include VueScaffold::RequestContext
  include VueScaffold::OriginCheck
end
