module VueScaffold
  # HTTP side of a scaffold controller. Scaffold actions themselves run over
  # the WebSocket (VueScaffold::ScaffoldChannel); over HTTP a scaffold
  # controller only serves:
  #
  #   - index as HTML: the page shell that boots the Vue client, so links and
  #     reloads of any scaffold URL work
  #   - actions the controller defines itself that must stay on HTTP (file
  #     uploads and downloads): JSON requests only, except the downloads the
  #     model declares (vs_download_actions: a link a browser opens); every
  #     one is prepared like a socket command (model, record, nesting,
  #     per-action authorization), whatever its format, and @model, @record,
  #     @config, @user and @json are set. Any other request (another format,
  #     forged or not) is answered 406 before the action runs.
  #
  # The routes of all scaffold actions stay defined: the socket dispatcher
  # routes commands with them.
  #
  # The model is resolved from the controller path (Blog::PostsController ->
  # Blog::Post) unless declared with `scaffold_model 'User'`.
  module Controller
    extend ActiveSupport::Concern

    included do
      layout -> { VueScaffold.config.layout }
      before_action :vs_init
      after_action :vs_set_headers
    end

    class_methods do
      def scaffold_model(name) = (@vs_model_name = name.to_s)

      def vs_model
        @vs_model_name ? @vs_model_name.constantize : VueScaffold::Model.model_for(controller_path, resolve_controller: false)
      end
    end

    # Page shell for browser navigation; data comes over the socket.
    def index
      respond_to do |format|
        format.html { render html: '', layout: VueScaffold.config.layout } # the layout boots the client
        format.any { head :not_found }
      end
    end

    private

    def vs_user
      current_user.try(:simulated_user) || current_user
    end

    def vs_init
      json = request.format.json?
      return if action_name == 'index' && !json # the page shell: no data
      model = self.class.vs_model
      return head(:not_found) unless model && VueScaffold::Paths.actions(model).include?(action_name) # (a routed action nobody declared: none, as over the socket)
      return head(:not_acceptable) unless json || model.vs_download_actions.include?(action_name) # JSON only, but a declared download (nothing unchecked)
      @json = {}
      @user = vs_user
      @scaffold = VueScaffold::Handler.new(model: model, action: action_name, params: params, session: session,
                                           path: request.path, verb: request.request_method, user: @user, current_user: current_user)
      halted = @scaffold.prepare
      @model = @scaffold.model
      @record = @scaffold.record
      @config = @scaffold.config
      vs_render(halted) if halted
    end

    def vs_render(result)
      @status = @scaffold.status
      if result.json && request.format.json?
        render json: @json.merge(result.json), status: result.status
      else
        head result.status
      end
    end

    def vs_set_headers
      return unless request.format.json?
      response.headers['vs-user'] = @user.login if @user
      response.headers['vs-env'] = Rails.env.to_s
      response.headers['vs-locale'] = I18n.locale.to_s
      response.headers['vs-status'] = @status if @status
      response.headers['Cache-Control'] = 'no-cache, no-store'
      response.headers['Pragma'] = 'no-cache'
      response.headers['Expires'] = 'Fri, 01 Jan 1990 00:00:00 GMT'
    end
  end
end
