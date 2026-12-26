// The context menu (VsContextMenu): what each kind of item sends, the confirm
// dialog, the preview before a restore, and uploads.
import { describe, it, expect, vi } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import { reactive } from 'vue'
import VsContextMenu from '../../frontend/components/VsContextMenu.vue'
import { createGlobals } from '../../frontend/globals'

// the moves and release of a drag reach the window (wherever the pointer goes)
const pointer = async (type, clientY = 0) => { const e = new Event(type); e.clientY = clientY; window.dispatchEvent(e); await Promise.resolve() }

function setup(items, answers = []) {
  const { $dialog, $i18n } = createGlobals()
  $dialog.data = reactive({})
  const $http = vi.fn((options) => Promise.resolve(answers.length ? answers.shift() : { data: {} }))
  const data = reactive({ visible: true, x: 10, y: 10, items })
  const wrapper = mount(VsContextMenu, {
    props: { data, vsid: 'view-1' },
    global: { config: { globalProperties: { $http, $dialog, $i18n } } }
  })
  const item = (label) => wrapper.findAll('a.dropdown-item').find((a) => a.text().includes(label))
  return { wrapper, $http, $dialog, item }
}

// a confirm dialog's buttons call their action with [event, finish]
const confirmYes = ($dialog, finish = () => {}) => $dialog.data.resolve.action([ {}, finish ])
const confirmNo = ($dialog, finish = () => {}) => $dialog.data.reject.action([ {}, finish ])

describe('VsContextMenu', () => {
  it('shows headers, items (disabled ones marked) and dividers', () => {
    const { wrapper } = setup([
      { header: 'Big project' },
      { label: 'Edit', icon: 'fa-edit', action: { method: 'GET', url: '/en/projects/:id/edit', id: 7 } },
      { divider: true },
      { label: 'Delete', disabled: true, action: { method: 'DELETE', url: '/en/projects/:id', id: 7 } }
    ])
    expect(wrapper.find('.vs-contextmenu-header').text()).toBe('Big project')
    const links = wrapper.findAll('a.dropdown-item')
    expect(links.map((a) => a.text())).toEqual([ 'Edit', 'Delete' ])
    expect(links[0].attributes('disabled')).toBeUndefined()
    expect(links[1].attributes('disabled')).toBeDefined()
    expect(wrapper.findAll('hr')).toHaveLength(1)
  })

  it('sends an action with the record id in its URL, params for a GET and a body otherwise', async () => {
    const { wrapper, $http, item } = setup([
      { label: 'Show', action: { method: 'GET', url: '/en/projects/:id', id: 7, params: { _nesting_: { parent: 'x' } } } },
      { label: 'Archive', action: { method: 'POST', url: '/en/projects/:id/archive', id: 7, params: { reason: 'old' } } }
    ])
    await item('Show').trigger('click')
    expect($http).toHaveBeenLastCalledWith({ method: 'GET', url: '/en/projects/7', headers: { 'vs-id': 'view-1' }, params: { _nesting_: { parent: 'x' } } })
    await item('Archive').trigger('click')
    expect($http).toHaveBeenLastCalledWith({ method: 'POST', url: '/en/projects/7/archive', headers: { 'vs-id': 'view-1' }, data: { reason: 'old' } })
    await flushPromises()
    expect(wrapper.emitted('close')).toHaveLength(2)
  })

  it('runs a client action (perform) and closes', async () => {
    const perform = vi.fn()
    const { wrapper, $http, item } = setup([ { label: 'Copy link', perform } ])
    await item('Copy link').trigger('click')
    expect(perform).toHaveBeenCalledOnce()
    expect($http).not.toHaveBeenCalled()
    expect(wrapper.emitted('close')).toHaveLength(1)
  })

  it('stays open after a toggle (keep_open), and ignores a disabled item', async () => {
    const perform = vi.fn()
    const { wrapper, item } = setup([ { label: 'Budget', keep_open: true, perform }, { label: 'Name', disabled: true, perform } ])
    await item('Budget').trigger('click')
    await item('Name').trigger('click')
    expect(perform).toHaveBeenCalledOnce()
    expect(wrapper.emitted('close')).toBeUndefined()
  })

  it('moves items of a drag group by their grip, within the group, and passes the new order on when let go', async () => {
    const reorder = vi.fn()
    const { wrapper } = setup([
      { label: 'Show all columns', perform: vi.fn() },
      { label: 'Name', drag: 'columns', key: 'name', reorder },
      { label: 'Budget', drag: 'columns', key: 'budget', reorder },
      { label: 'Tasks', drag: 'columns', key: 'tasks', reorder }
    ])
    // rows 30px high, one under the other
    wrapper.findAll('a.dropdown-item').forEach((a, i) => { a.element.getBoundingClientRect = () => ({ top: i * 30, height: 30 }) })
    expect(wrapper.findAll('.vs-contextmenu-grip')).toHaveLength(3)
    const grip = wrapper.findAll('.vs-contextmenu-grip')[0] // Name
    await grip.trigger('pointerdown', { pointerId: 1 })
    await pointer('pointermove', 100)     // below Tasks
    await pointer('pointermove', 1)       // above all: still not before the group's start
    await pointer('pointermove', 80)      // past the middle of Budget (75): between Budget and Tasks
    await pointer('pointermove', 110)     // past the middle of Tasks (105)
    expect(reorder).not.toHaveBeenCalled()
    await pointer('pointerup')
    expect(reorder).toHaveBeenCalledWith([ 'budget', 'tasks', 'name' ])
    expect(wrapper.emitted('close')).toBeUndefined()
  })

  it('asks before an action marked confirm, and sends it only when confirmed', async () => {
    const { $http, $dialog, item } = setup([
      { label: 'Delete', action: { method: 'DELETE', url: '/en/projects/:id', id: 7, confirm: true, confirm_text: 'Delete Big project?' } }
    ])
    await item('Delete').trigger('click')
    expect($dialog.data).toMatchObject({ label: 'Confirmation: Delete', text: 'Delete Big project?', css_class: 'is-danger', visible: true })
    expect($http).not.toHaveBeenCalled()

    const finish = vi.fn()
    confirmYes($dialog, finish)
    await flushPromises()
    expect($http).toHaveBeenCalledWith(expect.objectContaining({ method: 'DELETE', url: '/en/projects/7' }))
    expect(finish).toHaveBeenCalledOnce()
  })

  it('a refused confirmation sends nothing', async () => {
    const { $http, $dialog, item } = setup([ { label: 'Delete', action: { method: 'DELETE', url: '/en/projects/:id', id: 7, confirm: true } } ])
    await item('Delete').trigger('click')
    const finish = vi.fn()
    confirmNo($dialog, finish)
    await flushPromises()
    expect($http).not.toHaveBeenCalled()
    expect(finish).toHaveBeenCalledOnce() // the dialog closes
  })

  it('a batch confirmation lists the selected records', async () => {
    const { $dialog, item } = setup([
      { label: 'Delete', action: { method: 'POST', url: '/en/projects/batch', type: 'batch', confirm: true, params: { _batch_: [ { id: 1, label: 'Big' }, { id: 2, label: 'Small' } ] } } }
    ])
    await item('Delete').trigger('click')
    expect($dialog.data.label).toBe('Confirmation: Delete (Batch)')
    expect($dialog.data.text).toBe('<ol><li>Big</li><li>Small</li></ol>')
  })

  describe('preview (restoring a version)', () => {
    const restore = { label: 'Restore', action: { method: 'POST', url: '/en/audits/:id/restore', id: 'a1', preview: true, params: { item: 'x' } } }

    it('asks what would change, confirms with that answer, then restores the version the preview saw', async () => {
      const preview = { data: { _preview_: { changes: true, text: '<p>name: Old → New</p>', lock_version: 4 } } }
      const { $http, $dialog, item } = setup([ restore ], [ preview ])
      await item('Restore').trigger('click')
      expect($http).toHaveBeenCalledWith(expect.objectContaining({ method: 'POST', url: '/en/audits/a1/restore', data: { item: 'x', _preview_: true } }))
      await flushPromises()
      expect($dialog.data).toMatchObject({ label: 'Confirmation: Restore', text: '<p>name: Old → New</p>', css_class: 'is-danger', visible: true })

      confirmYes($dialog)
      await flushPromises()
      expect($http).toHaveBeenLastCalledWith(expect.objectContaining({ data: { item: 'x', _item_lock_version_: 4 } }))
      expect($http).toHaveBeenCalledTimes(2)
    })

    it('only tells when there is nothing to restore', async () => {
      const preview = { data: { _preview_: { changes: false, text: 'Already the current version' } } }
      const { $http, $dialog, item } = setup([ restore ], [ preview ])
      await item('Restore').trigger('click')
      await flushPromises()
      expect($dialog.data).toMatchObject({ text: 'Already the current version', css_class: 'is-info', resolve: null })
      expect($http).toHaveBeenCalledOnce()
    })
  })

  it('uploads the chosen files with the action params (objects as JSON, empty ones left out)', async () => {
    const { wrapper, $http } = setup([
      { label: 'Import', name: 'import', upload: true, action: { method: 'POST', url: '/en/projects/import', params: { _nesting_: { parent: 'groups', id: 3 }, overwrite: true, none: null } } }
    ])
    const input = wrapper.find('input[type=file]')
    const file = new File([ '{}' ], 'projects.json', { type: 'application/json' })
    Object.defineProperty(input.element, 'files', { value: [ file ] })
    await input.trigger('change')
    const options = $http.mock.calls[0][0]
    expect(options).toMatchObject({ method: 'POST', url: '/en/projects/import', headers: { 'Content-Type': 'multipart/form-data', 'vs-id': 'view-1' } })
    const form = options.data
    expect(form.get('files[]').name).toBe('projects.json')
    expect(form.get('_nesting_')).toBe('{"parent":"groups","id":3}')
    expect(form.get('overwrite')).toBe('true')
    expect(form.has('none')).toBe(false)
  })

  it('asks before an import the server says differs from the schema; continuing names the file the server kept (not sent twice)', async () => {
    const ask = { label: 'Columns differ', text: '<ul><li>Tasks</li></ul>', button: 'Import anyway', upload: 'a'.repeat(32) }
    const { wrapper, $http, $dialog } = setup([ { label: 'Import', name: 'import', upload: true, action: { method: 'POST', url: '/en/projects/import', params: { _nesting_: { parent: 'x' } } } } ], [ { data: { _confirm_: ask } } ])
    const input = wrapper.find('input[type=file]')
    Object.defineProperty(input.element, 'files', { value: [ new File([ '{}' ], 'projects.json') ] })
    await input.trigger('change')
    await flushPromises()
    expect($http).toHaveBeenCalledTimes(1)                                    // asked, nothing sent again yet
    expect([ $dialog.data.label, $dialog.data.resolve.label ]).toEqual([ 'Columns differ', 'Import anyway' ])
    confirmYes($dialog)
    await flushPromises()
    expect($http).toHaveBeenCalledTimes(2)
    const form = $http.mock.calls[1][0].data
    expect([ form.get('_upload_'), form.has('files[]'), form.get('_nesting_') ]).toEqual([ 'a'.repeat(32), false, '{"parent":"x"}' ])
  })

  it('a file the server no longer has is sent again, confirmed', async () => {
    const ask = { label: 'x', text: 'y', button: 'z', upload: 'b'.repeat(32) }
    const { wrapper, $http, $dialog } = setup([ { label: 'Import', name: 'import', upload: true, action: { method: 'POST', url: '/en/projects/import' } } ], [ { data: { _confirm_: ask } }, { data: { _reupload_: true } } ])
    const input = wrapper.find('input[type=file]')
    Object.defineProperty(input.element, 'files', { value: [ new File([ '{}' ], 'projects.json') ] })
    await input.trigger('change')
    await flushPromises()
    confirmYes($dialog)
    await flushPromises()
    expect($http).toHaveBeenCalledTimes(3)
    const form = $http.mock.calls[2][0].data
    expect([ form.get('files[]').name, form.get('_confirmed_') ]).toEqual([ 'projects.json', '1' ])
  })

  it('cancelling that question imports nothing, and the server drops the file it kept', async () => {
    const { wrapper, $http, $dialog } = setup([ { label: 'Import', name: 'import', upload: true, action: { method: 'POST', url: '/en/projects/import' } } ], [ { data: { _confirm_: { label: 'x', text: 'y', button: 'z', upload: 'c'.repeat(32) } } } ])
    const input = wrapper.find('input[type=file]')
    Object.defineProperty(input.element, 'files', { value: [ new File([ '{}' ], 'projects.json') ] })
    await input.trigger('change')
    await flushPromises()
    confirmNo($dialog)
    await flushPromises()
    expect($http).toHaveBeenCalledTimes(2)
    const form = $http.mock.calls[1][0].data
    expect([ form.get('_upload_'), form.get('_cancel_'), form.has('files[]') ]).toEqual([ 'c'.repeat(32), '1', false ])
  })

  describe('Upload CSV', () => {
    const preview = (extra = {}) => Object.assign({ upload: 'd'.repeat(32), hash: 'e'.repeat(64), label: 'Upload CSV: tasks.csv', text: '<p>1 new, 1 changed</p>', button: 'Upload 2 rows',
      counts: { new: 1, changed: 1, unchanged: 0, error: 0 }, rows: [ { line: 2, kind: 'changed', id: 't1', lock_version: 3 }, { line: 3, kind: 'new' } ] }, extra)
    const choose = async (wrapper) => {
      const input = wrapper.find('input[type=file]')
      Object.defineProperty(input.element, 'files', { value: [ new File([ 'Name\nx' ], 'tasks.csv') ] })
      await input.trigger('change')
      await flushPromises()
    }
    const menu = [ { label: 'Upload CSV', name: 'upload_csv', upload: true, action: { method: 'POST', url: '/en/tasks/upload_csv', params: { _nesting_: { parent: 'x' } } } } ]

    it('shows the preview; confirming applies the file the server kept, with each row as the preview found it', async () => {
      const { wrapper, $http, $dialog } = setup(menu, [ { data: { _csv_upload_: preview() } } ])
      await choose(wrapper)
      expect([ $dialog.data.label, $dialog.data.text, $dialog.data.resolve.label ]).toEqual([ 'Upload CSV: tasks.csv', '<p>1 new, 1 changed</p>', 'Upload 2 rows' ])
      confirmYes($dialog)
      await flushPromises()
      const form = $http.mock.calls[1][0].data
      expect([ form.get('_upload_'), form.get('_hash_'), form.get('_apply_'), form.has('files[]'), form.get('_nesting_') ]).toEqual([ 'd'.repeat(32), 'e'.repeat(64), '1', false, '{"parent":"x"}' ])
      expect(JSON.parse(form.get('_versions_'))).toEqual({ 2: [ 't1', 3 ], 3: null })
    })

    it('cancelled: nothing applied, and the server drops the file', async () => {
      const { wrapper, $http, $dialog } = setup(menu, [ { data: { _csv_upload_: preview() } } ])
      await choose(wrapper)
      confirmNo($dialog)
      await flushPromises()
      const form = $http.mock.calls[1][0].data
      expect([ form.get('_upload_'), form.get('_cancel_'), form.has('_apply_') ]).toEqual([ 'd'.repeat(32), '1', false ])
    })

    it('a row failing: the preview says why, with no button to upload; the file dropped', async () => {
      const { wrapper, $http, $dialog } = setup(menu, [ { data: { _csv_upload_: preview({ button: null, counts: { new: 0, changed: 0, unchanged: 0, error: 1 } }) } } ])
      await choose(wrapper)
      expect([ $dialog.data.css_class, $dialog.data.resolve ]).toEqual([ 'is-warning', null ])
      expect($http.mock.calls[1][0].data.get('_cancel_')).toBe('1')
    })
  })
})

