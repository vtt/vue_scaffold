require 'rails/generators'

module VueScaffold
  module Generators
    # Copies the sign-in pages' views into the app, to change them there:
    #
    #   bin/rails generate vue_scaffold:login_views            # pages, partials and layout
    #   bin/rails generate vue_scaffold:login_views --only style frame
    #
    # The app's copies win over the gem's (app/views/vue_scaffold/logins/,
    # app/views/layouts/vue_scaffold/login.html.erb); delete one to go back to
    # the gem's.
    class LoginViewsGenerator < Rails::Generators::Base
      source_root File.expand_path('../../../../app/views', __dir__)

      desc "Copy the sign-in pages' views (pages, the _frame and _style partials, the layout) into the app to customize them."

      class_option :only, type: :array, default: [], desc: 'Only these (new code password reset frame style layout)'

      VIEWS = { 'new' => 'vue_scaffold/logins/new.html.erb', 'code' => 'vue_scaffold/logins/code.html.erb',
                'password' => 'vue_scaffold/logins/password.html.erb', 'reset' => 'vue_scaffold/logins/reset.html.erb',
                'frame' => 'vue_scaffold/logins/_frame.html.erb', 'style' => 'vue_scaffold/logins/_style.html.erb',
                'layout' => 'layouts/vue_scaffold/login.html.erb' }.freeze

      def copy_views
        names = options[:only].presence || VIEWS.keys
        (names - VIEWS.keys).each { |name| say_status :skip, "#{name}: not one of #{VIEWS.keys.join(', ')}", :yellow }
        VIEWS.slice(*names).each_value { |path| copy_file path, "app/views/#{path}" }
      end
    end
  end
end
