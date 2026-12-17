// vite-plugin.mjs: the app's Vite build finds the client in the gem
// (VUE_SCAFFOLD_PATH), its imports in the app's node_modules
import { describe, it, expect } from 'vitest'
import { mkdtempSync, mkdirSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import vueScaffold from '../../vite-plugin.mjs'

const gem = resolve(__dirname, '../..')

describe('vite-plugin.mjs', () => {
  it("resolves vue_scaffold and vue_scaffold/<file> to the gem's frontend, its peers deduped", () => {
    const config = vueScaffold({ root: gem }).config()
    const [main, files] = config.resolve.alias
    expect('vue_scaffold'.replace(main.find, main.replacement)).toBe(join(gem, 'frontend/index.js'))
    expect('vue_scaffold/passkeys.js'.replace(files.find, files.replacement)).toBe(join(gem, 'frontend/passkeys.js'))
    expect(main.find.test('vue_scaffold_other')).toBe(false)
    expect(config.resolve.dedupe).toEqual(expect.arrayContaining(['vue', 'axios', 'bulma', '@tiptap/vue-3']))
    expect(config.server.fs.allow).toContain(gem)
  })

  it("names the peers the app hasn't installed", () => {
    const app = mkdtempSync(join(tmpdir(), 'vs-app-'))
    mkdirSync(join(app, 'node_modules/vue'), { recursive: true })
    const cwd = process.cwd()
    process.chdir(app)
    try {
      const plugin = vueScaffold({ root: gem })
      expect(() => plugin.configResolved()).toThrow(/lacks .*axios.*bulma/)
    } finally {
      process.chdir(cwd)
    }
  })

  it('without the path (Vite not run through vite_ruby, config/vite.rb missing): says so', () => {
    const saved = process.env.VUE_SCAFFOLD_PATH
    delete process.env.VUE_SCAFFOLD_PATH
    try {
      expect(() => vueScaffold()).toThrow(/VUE_SCAFFOLD_PATH is not set/)
    } finally {
      if (saved !== undefined) process.env.VUE_SCAFFOLD_PATH = saved
    }
  })
})
