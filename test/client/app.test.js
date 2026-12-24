// The app shell (App.vue): the color theme on <html>, client settings, and
// what it takes from every response (status line, messages, translations).
// Its screens are stubbed; requests go through a real axios with a fake adapter.
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { shallowMount, flushPromises } from '@vue/test-utils'
import { nextTick } from 'vue'
import axios from 'axios'
import App from '../../frontend/App.vue'
import VsNavbar from '../../frontend/components/VsNavbar.vue'
import { createGlobals } from '../../frontend/globals'

// The only components that import the gem's peer packages (tiptap, qrious),
// which this repo doesn't install (.npmrc): never shown in these tests.
vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

function setup({ answer, settingsMeta, slots = false } = {}) {
  document.head.innerHTML = settingsMeta ? `<meta name="vs-settings" content='${settingsMeta}'>` : ''
  const globals = createGlobals()
  const adapter = vi.fn(answer || ((config) => Promise.resolve({ data: {}, status: 200, statusText: 'OK', headers: {}, config })))
  globals.$http = axios.create({ adapter })
  globals.$transport = { signal: vi.fn() } // (messages to the channel: an import's result seen)
  const wrapper = shallowMount(App, { global: { config: { globalProperties: globals }, renderStubDefaultSlot: slots } }) // (slots: what goes in a stubbed component, the status line's jobs)
  return { wrapper, globals, adapter }
}

const ok = (data, headers = {}) => (config) => Promise.resolve({ data, status: 200, statusText: 'OK', headers, config })

describe('App', () => {
  beforeEach(() => document.documentElement.setAttribute('data-vs-theme', 'blue')) // what the server rendered

  describe('color theme', () => {
    it("leaves the server's theme until the user's choice is known", async () => {
      const { globals } = setup()
      globals.$util.shared.settings.site_theme = 'gold'
      await nextTick()
      expect(document.documentElement.getAttribute('data-vs-theme')).toBe('blue')
    })

    it("shows the user's own theme, else the site's", async () => {
      const { globals } = setup()
      Object.assign(globals.$util.shared.settings, { user_theme: null, site_theme: 'gold' })
      await nextTick()
      expect(document.documentElement.getAttribute('data-vs-theme')).toBe('gold')
      globals.$util.shared.settings.user_theme = 'dark'
      await nextTick()
      expect(document.documentElement.getAttribute('data-vs-theme')).toBe('dark')
    })

    it('takes the theme the navbar receives with the navigation, or after one is chosen (_theme_)', async () => {
      const globals = createGlobals()
      const answers = [
        { _navbar_: { cache_key: 'n1', items: [], theme: { user: null, site: 'forest' } } },
        { _theme_: { user: 'burgundy', site: 'forest' } }
      ]
      globals.$http = axios.create({ adapter: (config) => Promise.resolve({ data: answers.shift(), status: 200, headers: {}, config }) })
      shallowMount(App, { global: { config: { globalProperties: globals } } })
      shallowMount(VsNavbar, { global: { config: { globalProperties: globals } } })
      await globals.$http.get('/en/projects')
      await nextTick()
      expect(document.documentElement.getAttribute('data-vs-theme')).toBe('forest')
      await globals.$http.put('/en/users/theme', { name: 'burgundy' })
      await nextTick()
      expect(document.documentElement.getAttribute('data-vs-theme')).toBe('burgundy')
    })
  })

  describe('site logo', () => {
    it('shows at the navbar\'s left once set, leading to the dashboard; none without', async () => {
      const globals = createGlobals()
      globals.$i18n.locale = 'en'
      document.head.innerHTML = '<meta name="vs-mount" content="/admin">'
      globals.$http = axios.create({ adapter: (config) => Promise.resolve({ data: { _navbar_: { cache_key: 'n1', start: [], end: [] } }, status: 200, headers: {}, config }) })
      const navbar = shallowMount(VsNavbar, { global: { config: { globalProperties: globals } } })
      await globals.$http.get('/en/projects')
      await nextTick()
      expect(navbar.find('.vs-navbar-brand').exists()).toBe(false)
      globals.$util.shared.settings.site_logo = '/images/logo.svg'
      globals.$util.shared.settings.site_title = 'Acme'
      await nextTick()
      const brand = navbar.find('.vs-navbar-brand')
      expect(brand.attributes('href')).toBe('/admin') // (as the Home menu: no locale)
      expect(brand.find('img').attributes()).toMatchObject({ src: '/images/logo.svg', alt: 'Acme' })
      await brand.trigger('click')
      expect(navbar.emitted('navigate')[0][0]).toMatchObject({ url: '/admin', display: 0 })
    })
  })

  describe('client settings', () => {
    it('reads them from the page, and applies changes pushed by the server at once', () => {
      const { globals } = setup({ settingsMeta: '{"panel_popout":true}' })
      expect(globals.$util.shared.settings.panel_popout).toBe(true)
      window.dispatchEvent(new CustomEvent('vs:signal', { detail: { type: 'settings', settings: { panel_popout: false } } }))
      expect(globals.$util.shared.settings.panel_popout).toBe(false)
    })
  })

  describe('responses', () => {
    it('shows the status line, keeping earlier ones as history', async () => {
      const { wrapper, globals, adapter } = setup()
      adapter.mockImplementation(ok({}, { 'vs-status': 'Displaying projects', 'vs-user': 'admin', 'vs-xhr': String(Date.now()) }))
      await globals.$http.get('/en/projects')
      adapter.mockImplementation(ok({}, { 'vs-status': 'Project saved', 'vs-user': 'admin' }))
      await globals.$http.put('/en/projects/1', {})
      const status = wrapper.vm.status
      expect(status).toMatchObject({ success: true, message: 'Project saved', user: 'admin' })
      expect(status.history.map((h) => h.message)).toEqual([ 'Displaying projects' ])
    })

    it('marks a failed request in the status line', async () => {
      const { wrapper, globals, adapter } = setup()
      adapter.mockImplementation((config) => Promise.reject(Object.assign(new Error('409'), {
        config, response: { status: 409, data: {}, headers: { 'vs-status': 'Changed by someone else', 'vs-user': 'admin' } }
      })))
      await globals.$http.put('/en/projects/1', {}).catch(() => {})
      expect(wrapper.vm.status).toMatchObject({ success: false, message: 'Changed by someone else' })
    })

    it('shows a message the server sends (_message_), and merges translations (_i18n_) and the locale', async () => {
      const { globals, adapter } = setup()
      adapter.mockImplementation(ok({ _message_: { label: 'Restored', text: 'The project was restored', css_class: 'is-success' }, _i18n_: { scaffold: { buttons: { save: 'Sichern' } } } }, { 'vs-locale': 'de' }))
      await globals.$http.post('/en/audits/1/restore', {})
      expect(globals.$dialog.data).toMatchObject({ label: 'Restored', text: 'The project was restored', css_class: 'is-success', visible: true })
      expect(globals.$i18n.translate('scaffold', 'buttons.save', 'Save')).toBe('Sichern')
      expect(globals.$i18n.locale).toBe('de')
    })

    it('opens a dialog the server sends (_dialog_, e.g. the profile form) and the request succeeds', async () => {
      const { wrapper, globals, adapter } = setup()
      const form = { label: 'Update (Administrator)', components: [], buttons: [ { label: 'Update', primary: true } ] }
      adapter.mockImplementation(ok({ _dialog_: form }))
      const response = await globals.$http.get('/en/users/profile')
      expect(response.data._dialog_).toEqual(form)
      expect(wrapper.vm.dialog).toMatchObject({ label: 'Update (Administrator)', visible: true })
    })

    it('stamps requests with the translations version and a no-cache parameter', async () => {
      const { globals, adapter } = setup()
      globals.$i18n.data.cache_key = 't7'
      await globals.$http.get('/en/projects')
      const config = adapter.mock.calls.at(-1)[0]
      expect(config.headers['vs-i18n-cache-key']).toBe('t7')
      expect(config.params._xhr_).toEqual(expect.any(Number))
    })
  })

  it('navigating loads the screen and adds it to the browser history', async () => {
    const { wrapper, adapter } = setup()
    adapter.mockImplementation(ok({ _scaffold_: { config: {} }, _execjs_: null }))
    const push = vi.spyOn(history, 'pushState')
    wrapper.vm.navigate({ url: '/en/projects', label: 'Projects', display: 0 }, {})
    await flushPromises()
    expect(push).toHaveBeenCalledWith('Projects', 'Projects', '/en/projects')
    expect(wrapper.vm.view).toBe('scaffold')
    expect(wrapper.vm.scaffold).toMatchObject({ url: '/en/projects', prefetch: { scaffold: { config: {} } } })
  })

  it("another site's page never opens inside (its answer would be trusted): a tab of its own, cut off from this one", async () => {
    const { wrapper, adapter } = setup()
    const open = vi.spyOn(window, 'open').mockImplementation(() => null)
    const calls = adapter.mock.calls.length
    wrapper.vm.navigate({ url: 'https://evil.example/x', label: 'X', display: 0 }, {})
    wrapper.vm.navigate({ url: '/\\evil.example/x', label: 'X', display: 0 }, {})        // (a browser reads it as another site)
    wrapper.vm.navigate({ url: 'javascript:alert(1)', label: 'X', display: 2 }, {})
    await flushPromises()
    expect(adapter.mock.calls.length).toBe(calls)                              // nothing fetched
    expect(open.mock.calls).toEqual([ [ 'https://evil.example/x', '_blank', 'noopener,noreferrer' ] ])
    open.mockRestore()
  })

describe('App: notices over the socket', () => {
  it('shows a message sent to the user (an export cut short: why)', async () => {
    const { globals } = setup()
    window.dispatchEvent(new CustomEvent('vs:signal', { detail: { type: 'notice', message: { label: 'Export failed', text: '<p>too large</p>', css_class: 'is-danger' } } }))
    await nextTick()
    expect([ globals.$dialog.data.label, globals.$dialog.data.css_class ]).toEqual([ 'Export failed', 'is-danger' ])
  })
})

describe('App: imports in the background', () => {
  it('shows an import from its queuing to its result, sent over the socket', async () => {
    const { wrapper, globals } = setup({ answer: ok({ _import_: { id: 'job1' } }), slots: true })
    await globals.$http({ url: '/en/projects/deserialize', method: 'POST' })
    await nextTick()
    expect(wrapper.find('.vs-import').text()).toContain('0%')                                   // queued
    expect(wrapper.find('vs-status-stub .vs-import').exists()).toBe(true)                       // (in the status line, at its end)
    window.dispatchEvent(new CustomEvent('vs:signal', { detail: { type: 'import', id: 'job1', state: 'running', percent: 42, records: 4200 } }))
    await nextTick()
    expect(wrapper.find('.vs-import').text()).toContain('42% (4,200)')
    expect(wrapper.find('.vs-import progress').attributes('value')).toBe('42')
    window.dispatchEvent(new CustomEvent('vs:signal', { detail: { type: 'import', id: 'job1', state: 'done', ok: true, message: { label: 'Import finished', text: '<ul><li>Tasks</li></ul>', css_class: 'is-success' } } }))
    await nextTick()
    expect(wrapper.find('.vs-import').exists()).toBe(false)                                     // gone, and its result said
    expect([ globals.$dialog.data.label, globals.$dialog.data.css_class ]).toEqual([ 'Import finished', 'is-success' ])
  })

  it('marks a result seen when its dialog closes, and drops one seen in another browser', async () => {
    const { wrapper, globals } = setup()
    const done = (id) => window.dispatchEvent(new CustomEvent('vs:signal', { detail: { type: 'import', id, state: 'done', ok: true, message: { label: 'Import finished', text: 'ok', css_class: 'is-success' } } }))
    done('job2')
    await nextTick()
    done('job2')                                                                                // sent again (a reconnect): shown once
    await nextTick()
    globals.$dialog.data.visible = false                                                        // closed here
    await nextTick()
    expect(globals.$transport.signal).toHaveBeenCalledTimes(1)
    expect(globals.$transport.signal).toHaveBeenCalledWith('import_seen', { id: 'job2' })
    done('job3')
    await nextTick()
    window.dispatchEvent(new CustomEvent('vs:signal', { detail: { type: 'import', id: 'job3', state: 'seen' } })) // seen in another browser
    await nextTick()
    expect(globals.$dialog.data.visible).toBe(false)
    expect(globals.$transport.signal).toHaveBeenCalledTimes(1)                                  // (not sent back again)
    wrapper.unmount()
  })
})
})
