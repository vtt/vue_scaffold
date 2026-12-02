// The sort menu (VsScaffold): several columns, each A-Z or Z-A, in order,
// without Shift+click. Tapping a column cycles it A-Z, Z-A, off; the arrow
// buttons move it up or down; each change re-sorts the list, the menu stays.
import { describe, it, expect, vi } from 'vitest'
import { reactive } from 'vue'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const { sort_keys } = VsScaffold.computed
const { sort_contextmenu, sort_menu_items, set_sort_keys } = VsScaffold.methods

function list(sorting = {}) {
  const columns = { name: { label: 'Name', sortable: true }, budget: { label: 'Budget', sortable: true }, starts_on: { label: 'Starts', sortable: true } }
  const vm = reactive({
    vsid: 'list-1',
    sorting: {},
    sortable_columns: [ 'name', 'budget', 'starts_on' ],
    scaffold: { config: { route_path: '/en/projects', columns }, nesting: null, pagination: { page: 1, size: 25 }, searching: {}, sorting },
    contextmenu: { items: [], visible: false, show: vi.fn(function (x, y, items) { this.items = items; this.visible = true }) },
    $util: { clear_selection: () => {} },
    $i18n: { translate: (scope, key, fallback) => fallback },
    $http: vi.fn(() => Promise.resolve({ data: {} }))
  })
  Object.defineProperty(vm, 'sort_keys', { get: () => sort_keys.call(vm) })
  vm.sort_menu_items = () => sort_menu_items.call(vm)
  vm.set_sort_keys = (k) => set_sort_keys.call(vm, k)
  vm.sort_request = () => VsScaffold.methods.sort_request.call(vm)
  sort_contextmenu.call(vm, { clientX: 1, clientY: 2 })
  const item = (label) => vm.contextmenu.items.find((i) => (i.label || '').startsWith(label))
  const sent = () => vm.$http.mock.calls.at(-1)[0].params._sorting_
  return { vm, item, sent }
}

describe('VsScaffold sort menu', () => {
  it('lists the sort keys in order (place, caret, direction), then the other columns', () => {
    const { vm } = list({ _order_: [ 'budget', 'name' ], budget: 'sort-up', name: 'sort-down' })
    const rows = vm.contextmenu.items.filter((i) => i.label && !i.header)
    expect(rows.map((i) => [ i.label, i.badge, i.icon ])).toEqual([
      [ 'Default sorting', undefined, 'fa-undo' ],
      [ 'Budget (Z-A)', 1, 'fa-caret-up' ],
      [ 'Name (A-Z)', 2, 'fa-caret-down' ],
      [ 'Starts', undefined, 'fa-sort' ]
    ])
    expect(rows.every((i) => i.keep_open)).toBe(true)
  })

  it('a column cycles A-Z, Z-A, off, and each change re-sorts', () => {
    const { item, sent } = list()
    item('Starts').perform()
    expect(sent()).toEqual({ _order_: [ 'starts_on' ], starts_on: 'sort-down' })
    item('Name').perform()
    expect(sent()).toEqual({ _order_: [ 'starts_on', 'name' ], starts_on: 'sort-down', name: 'sort-down' })
    item('Starts').perform()
    expect(sent()).toEqual({ _order_: [ 'starts_on', 'name' ], starts_on: 'sort-up', name: 'sort-down' })
    item('Starts').perform()
    expect(sent()).toEqual({ _order_: [ 'name' ], name: 'sort-down' })
  })

  it('the arrows move a key up or down the order; the ends are disabled', () => {
    const { item, sent } = list({ _order_: [ 'name', 'budget', 'starts_on' ], name: 'sort-down', budget: 'sort-up', starts_on: 'sort-down' })
    const [ up, down ] = item('Name').buttons
    expect([ up.disabled, down.disabled ]).toEqual([ true, false ])
    item('Starts').buttons[0].perform()
    expect(sent()._order_).toEqual([ 'name', 'starts_on', 'budget' ])
    item('Name').buttons[1].perform()
    expect(sent()._order_).toEqual([ 'starts_on', 'name', 'budget' ])
    expect(item('Budget').buttons[1].disabled).toBe(true)
  })

  it('in the default order, the first column chosen replaces it, so any column can be #1', () => {
    // Users: sorted by login, which then cycles off; the default (updated at) is back
    const { item, sent } = list({ _order_: [ 'starts_on' ], starts_on: 'sort-up', _default_: true })
    expect(item('Starts').label).toBe('Starts (Z-A, default)')
    item('Name').perform()
    expect(sent()).toEqual({ _order_: [ 'name' ], name: 'sort-down' })
    item('Budget').perform() // no longer the default: added after it
    expect(sent()).toEqual({ _order_: [ 'name', 'budget' ], name: 'sort-down', budget: 'sort-down' })
  })

  it('in the default order, the default column itself changes direction (then it is chosen)', () => {
    const { item, sent } = list({ _order_: [ 'starts_on' ], starts_on: 'sort-down', _default_: true })
    item('Starts').perform()
    expect(sent()).toEqual({ _order_: [ 'starts_on' ], starts_on: 'sort-up' })
  })

  it('a default column sorted Z-A flips to A-Z instead of turning off (that would be the default again)', () => {
    const { item, sent } = list({ _order_: [ 'starts_on' ], starts_on: 'sort-up', _default_: true })
    item('Starts').perform()
    expect(sent()).toEqual({ _order_: [ 'starts_on' ], starts_on: 'sort-down' })
  })

  it('goes back to the default order, shown from the server\'s answer', async () => {
    const { item, sent, vm } = list({ _order_: [ 'name' ], name: 'sort-down' })
    vm.$http.mockImplementation(() => { vm.scaffold.sorting = { _order_: [ 'starts_on' ], starts_on: 'sort-up', _default_: true }; return Promise.resolve({ data: {} }) })
    item('Default sorting').perform()
    expect(sent()).toEqual({ _order_: [] })
    await Promise.resolve(); await Promise.resolve()
    expect(item('Starts (Z-A, default)').badge).toBe(1)
    expect(item('Default sorting').disabled).toBe(true) // already the default
  })
})
