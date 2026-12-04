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
    windows: [], recyclebin: { scaffold: null, visible: false }, parent_label: 'Example.org (Domains)',
    scaffold: { config: { route_path: '/en/projects', label: 'Projects' }, nesting: null, items: [] },
    $util: { shared: { settings: { panel_popout: popout } } },
    $i18n: { translate: (scope, key, fallback) => fallback },
    $http: vi.fn(() => Promise.resolve({ data: { _scaffold_: { config: {} } } }))
  })
  for (const name of [ 'toggle_recyclebin', 'recyclebin_close', 'popout_default', 'nest_popout', 'nest_restore', 'nest_close', 'nest_item', 'nest_window_focus', 'nest_identity' ]) vm[name] = (...a) => m[name].call(vm, ...a)
  Object.defineProperty(vm, 'recyclebin_open', { get: () => VsScaffold.computed.recyclebin_open.call(vm) })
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
