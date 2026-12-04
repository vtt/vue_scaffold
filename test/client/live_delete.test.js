// A record deleted elsewhere (a live signal): everything open for it closes
// (its docked form or list, its windows, hidden ones too), and a dialog says so.
import { describe, it, expect, vi } from 'vitest'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

function list() {
  const item = { id: 'g1', _label_: 'Listmaster <b>', _scaffold_: { url: '/en/memberships' }, _hidden_: true }
  const vm = {
    windows: [ { kind: 'panel', item_id: 'g1', data: {} }, { kind: 'scaffold', item_id: 'g1', data: {}, hidden: true }, { kind: 'panel', item_id: 'g2', data: {} } ],
    scaffold: { items: [ item ] },
    $dialog: { alert: vi.fn() },
    $i18n: { translate: (scope, key, fallback) => fallback }
  }
  return { vm, item }
}

describe('VsScaffold: a record deleted elsewhere', () => {
  it('closes what was open for it, docked or in windows, and says so (the label escaped)', () => {
    const { vm, item } = list()
    VsScaffold.methods.nest_remove_deleted.call(vm, 'g1', item)
    expect(vm.windows.map((w) => w.item_id)).toEqual([ 'g2' ]) // another record's form stays
    expect([ item._scaffold_, item._panel_, item._hidden_ ]).toEqual([ null, null, false ])
    expect(vm.$dialog.alert).toHaveBeenCalledWith('Record deleted', "'Listmaster &lt;b&gt;' was deleted: what was open for it has been closed.", 'is-warning')
  })

  it('a window of a record no longer on the page closes too; with nothing open, no dialog', () => {
    const { vm } = list()
    VsScaffold.methods.nest_remove_deleted.call(vm, 'g2', null)
    expect(vm.windows.map((w) => w.item_id)).toEqual([ 'g1', 'g1' ])
    expect(vm.$dialog.alert).toHaveBeenCalledTimes(1)
    VsScaffold.methods.nest_remove_deleted.call(vm, 'g9', null)
    expect(vm.$dialog.alert).toHaveBeenCalledTimes(1)
  })
})
