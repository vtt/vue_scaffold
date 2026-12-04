// The recycle bin opens like a nested list: in a window (config panel_popout)
// or docked above the list, and moves between the two.
import { describe, it, expect, vi } from 'vitest'
import { reactive } from 'vue'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const m = VsScaffold.methods
const RECYCLEBIN = VsScaffold.computed.recyclebin_id.call({})

function list(popout) {
  const vm = reactive({
    windows: [], recyclebin: { scaffold: null, visible: false, hidden: false }, parent_label: 'Example.org (Domains)', panel: null, child_counts: {},
    scaffold: { config: { route_path: '/en/projects', label: 'Projects' }, nesting: null, items: [] },
    $util: { shared: { settings: { panel_popout: popout } } },
    $i18n: { translate: (scope, key, fallback) => fallback },
    $http: vi.fn(() => Promise.resolve({ data: { _scaffold_: { config: {} } } }))
  })
  for (const name of [ 'toggle_recyclebin', 'recyclebin_close', 'popout_default', 'nest_popout', 'nest_restore', 'nest_close', 'nest_item', 'nest_window_focus', 'nest_identity' ]) vm[name] = (...a) => m[name].call(vm, ...a)
  Object.defineProperty(vm, 'recyclebin_open', { get: () => VsScaffold.computed.recyclebin_open.call(vm) })
  Object.defineProperty(vm, 'nests', { get: () => VsScaffold.computed.nests.call(vm) })
  for (const name of [ 'nest_windows', 'nest_reveal', 'nest_context', 'nest_restorable' ]) vm[name] = (...a) => m[name].call(vm, ...a)
  vm.nesting_close = vi.fn()
  return vm
}
const click = { target: { blur: () => {} } }
const settle = () => new Promise((resolve) => setTimeout(resolve, 0))

describe('VsScaffold recycle bin', () => {
  it('opens in a window when panels pop out, titled with the trail of the record it is nested in; again brings it to the front; closing it closes the window', async () => {
    const vm = list(true)
    vm.toggle_recyclebin(click)
    await settle()
    expect(vm.windows.map((w) => [ w.item_id, w.context ])).toEqual([ [ RECYCLEBIN, 'Example.org (Domains)' ] ]) // the record the list is nested in (its title names the bin)
    expect([ vm.recyclebin.visible, vm.recyclebin_open ]).toEqual([ false, true ])
    vm.toggle_recyclebin(click)
    expect([ vm.windows.length, vm.windows[0].focus ]).toEqual([ 1, 1 ]) // not a second one
    vm.nest_close({ item_id: RECYCLEBIN, popped: true, key: 1 })
    expect(vm.recyclebin_open).toBe(false)
  })

  it('docks above the list otherwise; pops out and docks back', async () => {
    const vm = list(false)
    vm.toggle_recyclebin(click)
    await settle()
    expect([ vm.recyclebin.visible, vm.windows.length ]).toEqual([ true, 0 ])
    const nest = { kind: 'scaffold', item_id: RECYCLEBIN, data: vm.recyclebin.scaffold, context: 'x', key: 1 }
    vm.nest_popout(nest)
    expect([ vm.recyclebin.visible, vm.windows.map((w) => w.item_id) ]).toEqual([ false, [ RECYCLEBIN ] ])
    vm.nest_restore(nest)
    expect([ vm.recyclebin.visible, vm.windows.length ]).toEqual([ true, 0 ])
    vm.toggle_recyclebin(click) // docked: closed
    expect(vm.recyclebin_open).toBe(false)
  })
})

describe('VsScaffold closing a list window with windows of its own open', () => {
  function withMemberships() {
    const vm = list(true)
    vm.nesting_close = vi.fn()
    vm.nest_windows = (...a) => m.nest_windows.call(vm, ...a)
    const data = { url: '/en/memberships', params: { _nesting_: '{"group":"g1"}' } }
    vm.windows.push({ kind: 'scaffold', data: data, item_id: 'g1', context: 'Listmaster (Groups)' })
    return { vm, w: vm.windows[0] }
  }
  // (nest_key: the same data object gives the same key)
  const nestOf = (vm, w) => vm.nests.find((n) => n.data === w.data)

  it('hides it while its recycle bin is open (the bin keeps its parent); opened again, it shows as it was', () => {
    const { vm, w } = withMemberships()
    const nest = nestOf(vm, w)
    vm.nest_windows(nest, 1)                  // its recycle bin popped out
    vm.nest_close(nest)
    expect([ vm.windows.length, w.hidden ]).toEqual([ 1, true ])
    expect(nestOf(vm, w).hidden).toBe(true)
    vm.nest_window_focus('scaffold', 'g1', w.data) // the Memberships count clicked again
    expect([ w.hidden, w.focus ]).toEqual([ false, 1 ])
  })

  it('a hidden one goes when its last window closes; without windows of its own, it closes at once', () => {
    const { vm, w } = withMemberships()
    const nest = nestOf(vm, w)
    vm.nest_windows(nest, 1)
    vm.nest_close(nest)
    vm.nest_windows(nest, 0)                  // the bin closed
    expect(vm.windows.length).toBe(0)
    const other = withMemberships()
    other.vm.nest_close(nestOf(other.vm, other.w))
    expect(other.vm.windows.length).toBe(0)
  })
})

describe('VsScaffold closing a docked list with windows open below it', () => {
  function docked() {
    const vm = list(false)
    const item = { id: 'g1', _label_: 'Listmaster', _scaffold_: { url: '/en/memberships', params: { _nesting_: { parent: 'Group', parent_id: 'g1', association: 'memberships' } } } }
    vm.scaffold.items.push(item)
    vm.scaffold.config.columns = { memberships: { association: { multiple: true, route_path: '/en/memberships' } } }
    vm.scaffold.config.model = 'Group'
    for (const name of [ 'association', 'nest_open' ]) vm[name] = (...a) => m[name].call(vm, ...a)
    return { vm, item: vm.scaffold.items[0], nest: () => vm.nests.find((n) => n.item_id == 'g1') }
  }

  it('hides its row while a window below it is open; its count clicked again shows it as it was', () => {
    const { vm, item, nest } = docked()
    vm.nest_windows(nest(), 1)                  // its recycle bin popped out
    vm.nest_close(nest())
    expect([ item._hidden_, nest().hidden, vm.nesting_close.mock.calls.length ]).toEqual([ true, true, 0 ])
    vm.association(item, 'memberships', {})     // the same list again
    expect([ item._hidden_, vm.$http.mock.calls.length ]).toEqual([ false, 0 ]) // shown, not loaded anew
  })

  it('closes for good once nothing below it is open; and with nothing open below, at once', () => {
    const { vm, item, nest } = docked()
    vm.nest_windows(nest(), 1)
    vm.nest_close(nest())
    vm.nest_windows(nest(), 0)
    expect([ item._hidden_, vm.nesting_close.mock.calls[0][0] ]).toEqual([ false, 'g1' ])
    const other = docked()
    other.vm.nest_close(other.nest())
    expect(other.vm.nesting_close.mock.calls[0][0]).toBe('g1')
  })

  it('counts windows open at any depth: its own, and those below its docked lists', () => {
    const { vm, nest } = docked()
    expect(VsScaffold.computed.windows_below.call(vm)).toBe(0)
    vm.nest_windows(nest(), 2)                  // two open below the docked memberships list
    vm.windows.push({ kind: 'panel', item_id: 'g1', data: { label: 'Edit (Group)' } })
    expect(VsScaffold.computed.windows_below.call(vm)).toBe(3)
  })

  it('a window docked back into a hidden list shows it, and asks the list above to show its own', () => {
    const { vm, item, nest } = docked()
    vm.nest_windows(nest(), 1)
    vm.nest_close(nest())
    vm.vs_window = { hidden: true }; vm.$emit = vi.fn()
    vm.nest_reveal(nest())
    expect(item._hidden_).toBe(false)
    expect(vm.$emit).toHaveBeenCalledWith('reveal')
  })
})
