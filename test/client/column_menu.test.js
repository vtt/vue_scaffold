// The column header's context menu (VsScaffold): hide a column, show or hide
// any list column, show them all again; the choice shows at once and is saved
// with PUT <list>/preferences (kept in the person's preferences).
import { describe, it, expect, vi } from 'vitest'
import { reactive } from 'vue'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const { visible_columns, hidden_columns } = VsScaffold.computed
const { column_contextmenu, column_menu_items, save_hidden_columns } = VsScaffold.methods

function list({ hidden = [], route_path = '/en/projects', answer } = {}) {
  const columns = { name: { label: 'Name' }, budget: { label: 'Budget' }, tasks: { label: 'Tasks' } }
  const vm = reactive({
    vsid: 'list-1',
    scaffold: { config: { route_path, columns, list: { columns: [ 'name', 'budget', 'tasks' ] } }, nesting: null, preferences: { hidden_columns: hidden } },
    contextmenu: { items: [], show: vi.fn(function (x, y, items) { this.items = items }) },
    $util: { clear_selection: () => {} },
    $i18n: { translate: (scope, key, fallback) => fallback },
    $http: vi.fn(answer || ((options) => Promise.resolve({ data: { _preferences_: { hidden_columns: options.data.hidden_columns } } })))
  })
  Object.defineProperty(vm, 'hidden_columns', { get: () => hidden_columns.call(vm) })
  Object.defineProperty(vm, 'visible_columns', { get: () => visible_columns.call(vm) })
  vm.save_hidden_columns = (h) => save_hidden_columns.call(vm, h)
  vm.column_menu_items = (c) => column_menu_items.call(vm, c)
  const menu = (col = 'budget') => {
    column_contextmenu.call(vm, col, { clientX: 1, clientY: 2 })
    return vm.contextmenu.show.mock.calls.at(-1)[2]
  }
  return { vm, menu }
}

describe('VsScaffold column menu', () => {
  it('from the list\'s menu (no column: phones, iOS), it has no "Hide this column"', () => {
    const { vm } = list()
    VsScaffold.methods.column_contextmenu.call(vm, null, { clientX: 1, clientY: 2 })
    expect(vm.contextmenu.items.map((i) => i.label || i.header || '-')).toEqual([ 'Columns', '-', 'Name', 'Budget', 'Tasks' ])
  })

  it('lists every list column, checked when shown', () => {
    const { menu } = list({ hidden: [ 'tasks' ] })
    const items = menu()
    expect(items.map((i) => i.label || i.header || '-')).toEqual([ 'Columns', 'Hide this column', 'Show all columns', '-', 'Name', 'Budget', 'Tasks' ])
    expect(items.slice(4).map((i) => i.icon)).toEqual([ 'fa-check-square', 'fa-check-square', 'fa-square' ])
    expect(items.at(-1).icon_style).toBe('far') // an outline square: unticked
  })

  it('hides a column at once and saves it', async () => {
    const { vm, menu } = list()
    menu('budget')[1].perform()
    expect(vm.visible_columns).toEqual([ 'name', 'tasks' ])
    expect(vm.$http).toHaveBeenCalledWith(expect.objectContaining({ method: 'PUT', url: '/en/projects/preferences', data: { hidden_columns: [ 'budget' ] } }))
  })

  it('a column toggle keeps the menu open, its checkmarks updated, for more', () => {
    const { vm, menu } = list()
    const items = menu('budget')
    const tasks = items.find((i) => i.label == 'Tasks')
    expect(tasks.keep_open).toBe(true)
    tasks.perform()
    vm.contextmenu.items.find((i) => i.label == 'Name').perform()
    expect(vm.visible_columns).toEqual([ 'budget' ])
    expect(vm.contextmenu.items.slice(4).map((i) => i.icon)).toEqual([ 'fa-square', 'fa-check-square', 'fa-square' ])
    expect(vm.contextmenu.items.find((i) => i.label == 'Budget').disabled).toBe(true) // the last one stays
    expect(vm.$http.mock.calls.map((c) => c[0].data.hidden_columns)).toEqual([ [ 'tasks' ], [ 'tasks', 'name' ] ])
  })

  it('keeps one column: the last cannot be hidden', () => {
    const { menu } = list({ hidden: [ 'budget', 'tasks' ] })
    const items = menu('name')
    expect(items[1].disabled).toBe(true)
    expect(items.find((i) => i.label == 'Name').disabled).toBe(true)
  })

  it('shows all again; the recycle bin saves to its model', () => {
    const { vm, menu } = list({ hidden: [ 'tasks' ], route_path: '/en/projects/recycle_list' })
    menu().find((i) => i.label == 'Show all columns').perform()
    expect(vm.visible_columns).toEqual([ 'name', 'budget', 'tasks' ])
    expect(vm.$http.mock.calls[0][0].url).toBe('/en/projects/preferences')
  })

  it('takes the choice back when saving fails', async () => {
    const { vm, menu } = list({ answer: () => Promise.reject(new Error('403')) })
    menu('budget')[1].perform()
    expect(vm.visible_columns).toEqual([ 'name', 'tasks' ])
    await new Promise((r) => setTimeout(r))
    expect(vm.visible_columns).toEqual([ 'name', 'budget', 'tasks' ])
  })
})
