// VueScaffold's client in the app's Vite build. The app's vite.config loads
// this from the gem, wherever Bundler installed it (config/vite.rb passes
// the path: VueScaffold::Vite.configure, VUE_SCAFFOLD_PATH):
//
//   import { pathToFileURL } from 'node:url'
//   const { default: vueScaffold } = await import(pathToFileURL(`${process.env.VUE_SCAFFOLD_PATH}/vite-plugin.mjs`).href)
//   export default defineConfig({ plugins: [RubyPlugin(), vue(), vueScaffold()] })
//
// It resolves `vue_scaffold` and `vue_scaffold/<file>` to the gem's
// frontend/, the client's own imports (its peerDependencies: Vue, Bulma,
// Font Awesome, ...) from the app's node_modules (dedupe: one copy, the
// app's), and lets the dev server serve the gem's files. A peer the app
// hasn't installed stops the build, named (bin/rails generate
// vue_scaffold:install adds them to package.json). Nothing imported here:
// it runs from the gem's folder, outside the app's node_modules.
import { existsSync, readFileSync } from 'node:fs'
import { join } from 'node:path'

export default function vueScaffold({ root = process.env.VUE_SCAFFOLD_PATH } = {}) {
  if (!root) {
    throw new Error('vue_scaffold: VUE_SCAFFOLD_PATH is not set: run Vite through vite_ruby (bin/vite), with config/vite.rb calling VueScaffold::Vite.configure (bin/rails generate vue_scaffold:install)')
  }
  const frontend = join(root, 'frontend')
  const peers = Object.keys(JSON.parse(readFileSync(join(root, 'package.json'), 'utf8')).peerDependencies || {})
  const app = process.cwd() // (vite_ruby runs Vite from the app's root)
  return {
    name: 'vue_scaffold',
    enforce: 'pre',
    config: () => ({
      resolve: {
        alias: [
          { find: /^vue_scaffold$/, replacement: join(frontend, 'index.js') },
          { find: /^vue_scaffold\//, replacement: `${frontend}/` },
        ],
        dedupe: peers,
      },
      css: { preprocessorOptions: { scss: { loadPaths: [join(app, 'node_modules')] } } }, // (the client's @import 'bulma/...')
      server: { fs: { allow: [app, root] } },
    }),
    configResolved: () => {
      const missing = peers.filter((name) => !existsSync(join(app, 'node_modules', name)))
      if (missing.length) {
        throw new Error(`vue_scaffold: the app's node_modules lacks ${missing.join(', ')} (the client's peerDependencies): add them to package.json (bin/rails generate vue_scaffold:install does), then npm install`)
      }
    },
  }
}
