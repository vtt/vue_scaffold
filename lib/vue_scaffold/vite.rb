# VueScaffold's client for the app's Vite build (vite_ruby), from the gem
# wherever Bundler installed it: a version, a git revision, a local checkout
# (bundle config local.vue_scaffold). In the app's config/vite.rb (which
# vite_ruby loads before running Vite):
#
#   require 'vue_scaffold/vite'
#   VueScaffold::Vite.configure
#
# Passes the gem's path to Vite (VUE_SCAFFOLD_PATH: vite.config loads
# vite-plugin.mjs from it) and watches its client, so vite_ruby's autoBuild
# rebuilds when it changes. Nothing else of the gem (or Rails) is loaded.
module VueScaffold
  module Vite
    ROOT = File.expand_path('../..', __dir__)

    module_function

    def configure(vite = ViteRuby)
      vite.env['VUE_SCAFFOLD_PATH'] = ROOT
      watched = vite.config.watch_additional_paths
      [ "#{ROOT}/frontend/**/*", "#{ROOT}/package.json", "#{ROOT}/vite-plugin.mjs" ].each do |path|
        watched << path unless watched.include?(path)
      end
    end
  end
end
