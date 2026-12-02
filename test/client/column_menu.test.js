// The column header's context menu (VsScaffold): hide a column, show or hide
// any list column, show them all again; the choice shows at once and is saved
// with PUT <list>/preferences (kept in the person's preferences).
import { describe, it, expect, vi } from 'vitest'
import { reactive } from 'vue'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const { visible_columns, hidden_columns } = VsScaffold.computed
const { column_contextmenu, save_hidden_columns } = VsScaffold.methods

function list({ hidden = [], route_path = '/en/projects', answer } = {}) {
  const columns = { name: { label: 'Name' }, budget: { label: 'Budget' }, tasks: { label: 'Tasks' } }
  const vm = reactive({
    vsid: 'list-1',
    scaffold: { config: { route_path, columns, list: { columns: [ 'name', 'budget', 'tasks' ] } }, nesting: null, preferences: { hidden_columns: hidden } },
    contextmenu: { show: vi.fn() },
    $util: { clear_selection: () => {} },
    $i18n: { translate: (scope, key, fallback) => fallback },
    $http: vi.fn(answer || ((options) => Promise.resolve({ data: { _preferences_: { hidden_columns: options.data.hidden_columns } } })))
  })
  Object.defineProperty(vm, 'hidden_columns', { get: () => hidden_columns.call(vm) })
  Object.defineProperty(vm, 'visible_columns', { get: () => visible_columns.call(vm) })
  vm.save_hidden_columns = (h) => save_hidden_columns.call(vm, h)
  const menu = (col = 'budget') => {
    column_contextmenu.call(vm, col, { clientX: 1, clientY: 2 })
    return vm.contextmenu.show.mock.calls.at(-1)[2]
  }
  return { vm, menu }
}

describe('VsScaffold column menu', () => {
  it('lists every list column, checked when shown', () => {
    const { menu } = list({ hidden: [ 'tasks' ] })
    const items = menu()
    expect(items.map((i) => i.label || i.header || '-')).toEqual([ 'Columns', 'Hide this column', 'Show all columns', '-', 'Name', 'Budget', 'Tasks' ])
    expect(items.slice(4).map((i) => i.icon)).toEqual([ 'fa-check-square', 'fa-check-square', 'fa-square' ])
  })

  it('hides a column at once and saves it', async () => {
    const { vm, menu } = list()
    menu('budget')[1].perform()
    expect(vm.visible_columns).toEqual([ 'name', 'tasks' ])
    expect(vm.$http).toHaveBeenCalledWith(expect.objectContaining({ method: 'PUT', url: '/en/projects/preferences', data: { hidden_columns: [ 'budget' ] } }))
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
