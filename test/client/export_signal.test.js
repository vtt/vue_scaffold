// An export made in the background (App.vue, export_signal): its progress at
// the bottom of the page; ready, the browser that asked downloads it at once
// (and tells the others: seen), even when the result beats the request's
// answer; another browser offers its link; downloaded elsewhere, dropped.
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { shallowMount, flushPromises } from '@vue/test-utils'
import axios from 'axios'
import App from '../../frontend/App.vue'
import { createGlobals } from '../../frontend/globals'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

function setup() {
  document.head.innerHTML = ''
  const globals = createGlobals()
  globals.$http = axios.create({ adapter: (config) => Promise.resolve({ data: { _export_: { id: 'e1' } }, status: 200, statusText: 'OK', headers: {}, config }) })
  globals.$transport = { signal: vi.fn() }
  globals.$dialog.alert = vi.fn()
  const wrapper = shallowMount(App, { global: { config: { globalProperties: globals } } })
  return { wrapper, globals }
}

const signal = (detail) => window.dispatchEvent(new CustomEvent('vs:signal', { detail }))
const ready = { type: 'export', id: 'e1', state: 'done', ok: true, url: '/en/projects/serialize_download?_export_=e1', message: { label: 'Export ready', text: '<a>file</a>', css_class: 'is-success' } }

describe('background exports', () => {
  let assign
  beforeEach(() => { vi.useFakeTimers(); assign = vi.fn(); Object.defineProperty(window, 'location', { value: { ...window.location, assign }, writable: true }) })
  afterEach(() => vi.useRealTimers())

  it('asked here: progress shown, then downloaded at once, the others told (seen)', async () => {
    const { wrapper, globals } = setup()
    await globals.$http.get('/en/projects/serialize_all', { params: { _background_: 1 } })
    signal({ type: 'export', id: 'e1', state: 'running', records: 1200 })
    await flushPromises()
    expect(wrapper.vm.exports.e1).toEqual({ records: 1200 })
    signal(ready)
    expect(assign).toHaveBeenCalledWith(ready.url)
    expect(globals.$transport.signal).toHaveBeenCalledWith('import_seen', { id: 'e1' })
    expect(wrapper.vm.exports.e1).toBeUndefined()
    expect(globals.$dialog.alert).not.toHaveBeenCalled()
  })

  it("its result before the request's answer (a small export): downloaded when the answer comes", async () => {
    const { globals } = setup()
    signal(ready)
    expect(assign).not.toHaveBeenCalled()
    await globals.$http.get('/en/projects/serialize_all', { params: { _background_: 1 } })
    expect(assign).toHaveBeenCalledWith(ready.url)
    vi.advanceTimersByTime(3000)
    expect(globals.$dialog.alert).not.toHaveBeenCalled()
  })

  it('asked in another browser: its link offered (after a moment); downloaded there first, nothing', () => {
    const { globals } = setup()
    signal(ready)
    vi.advanceTimersByTime(3000)
    expect(assign).not.toHaveBeenCalled()
    expect(globals.$dialog.alert).toHaveBeenCalledWith('Export ready', '<a>file</a>', 'is-success')
    const other = setup()
    signal({ ...ready, id: 'e2' })
    signal({ type: 'export', id: 'e2', state: 'seen' })
    vi.advanceTimersByTime(3000)
    expect(other.globals.$dialog.alert).not.toHaveBeenCalled()
  })
})

describe('the Export action (VsScaffold.download_action)', () => {
  it('a background one: a request with _background_ (the socket passes it to HTTP), no page left', async () => {
    const { default: VsScaffold } = await import('../../frontend/components/VsScaffold.vue')
    const get = vi.fn(() => Promise.resolve({ data: { _export_: { id: 'e1' } } }))
    const assign = vi.fn()
    Object.defineProperty(window, 'location', { value: { ...window.location, assign }, writable: true })
    const vm = { scaffold: { nesting: { parent: 'Group' } }, $http: { get }, $dialog: { alert: vi.fn() } }
    VsScaffold.methods.download_action.call(vm, { url: '/en/projects/serialize_all', background: true }, 'collection', null, [])
    expect(get).toHaveBeenCalledWith('/en/projects/serialize_all', { params: { _nesting_: { parent: 'Group' }, _background_: 1 } })
    expect(assign).not.toHaveBeenCalled()
    VsScaffold.methods.download_action.call(vm, { url: '/en/projects/serialize_all' }, 'collection', null, []) // (not background: a link, as before)
    expect(assign).toHaveBeenCalled()
  })
})

describe('the CSV export (list_state)', () => {
  it('opens the list as it stands: its search, sort and nesting in the link', async () => {
    const { default: VsScaffold } = await import('../../frontend/components/VsScaffold.vue')
    const assign = vi.fn()
    Object.defineProperty(window, 'location', { value: { ...window.location, assign }, writable: true })
    const searching = { text: 'vpn', columns: { name: { operator: 'contains', value1: 'a' } } }
    const sorting = { _order_: [ 'name' ], name: 'sort-down' }
    const vm = { scaffold: { nesting: { parent: 'Group', parent_id: 7 }, searching, sorting }, $http: { get: vi.fn() } }
    VsScaffold.methods.download_action.call(vm, { url: '/en/projects/download_csv', list_state: true }, 'collection', null, [])
    const url = new URL(assign.mock.calls[0][0], 'https://example.org')
    expect(url.pathname).toBe('/en/projects/download_csv')
    expect(JSON.parse(url.searchParams.get('_searching_'))).toEqual(searching)
    expect(JSON.parse(url.searchParams.get('_sorting_'))).toEqual(sorting)
    expect(JSON.parse(url.searchParams.get('_nesting_'))).toEqual({ parent: 'Group', parent_id: 7 })
    VsScaffold.methods.download_action.call(vm, { url: '/en/projects/serialize_all' }, 'collection', null, []) // (another download: no search sent)
    expect(new URL(assign.mock.calls[1][0], 'https://example.org').searchParams.has('_searching_')).toBe(false)
  })
})

describe('the status line, and a reload', () => {
  beforeEach(() => { vi.useFakeTimers(); sessionStorage.clear() })
  afterEach(() => vi.useRealTimers())

  it('says what runs on what, the count readable: "Exporting Email domains: 232,000"', () => {
    const { wrapper } = setup()
    expect(wrapper.vm.job_text('exporting', 'Exporting', { label: 'Email domains' })).toBe('Exporting Email domains')
    expect(wrapper.vm.job_text('importing', 'Importing', {})).toBe('Importing')
  })

  it('a tab reloaded while its export runs: still downloads it when ready', async () => {
    const assign = vi.fn()
    Object.defineProperty(window, 'location', { value: { ...window.location, assign }, writable: true })
    const first = setup()
    await first.globals.$http.get('/en/projects/serialize_all', { params: { _background_: 1 } })
    first.wrapper.unmount()
    const reloaded = setup() // (the same tab: its session storage)
    signal(ready)
    expect(assign).toHaveBeenCalledWith(ready.url)
    expect(reloaded.globals.$dialog.alert).not.toHaveBeenCalled()
    expect(JSON.parse(sessionStorage.getItem('vs-asked-exports'))).toEqual([])
  })
})
