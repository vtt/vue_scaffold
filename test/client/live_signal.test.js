// How a list (VsScaffold) takes a live signal for its model: its own changes
// are skipped (it updated itself from the response), changes from anywhere
// else refresh the row, even ones made in this browser outside the list (the
// profile dialog editing a row of Users).
import { describe, it, expect, vi } from 'vitest'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

// peer packages this repo doesn't install (.npmrc), imported through the form inputs
vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

// a list showing Users with one row, its handlers spied on
function list(row = {}) {
  const item = { id: 'u1', name: 'Jane', ...row }
  const vm = {
    vsid: 'list-1',
    windows: [],
    scaffold: { config: { model: 'VueScaffold::User' }, items: [ item ] },
    live_refresh_row_soon: vi.fn(),
    live_list_changed: vi.fn()
  }
  const signal = (fields) => VsScaffold.methods.live_signal.call(vm, { type: 'change', model: 'VueScaffold::User', id: 'u1', action: 'updated', by: 'me', own: true, view: null, ...fields })
  return { vm, item, signal }
}

describe('VsScaffold live_signal', () => {
  it('refreshes the row for a change made in this browser outside the list (a dialog)', () => {
    const { vm, item, signal } = list()
    signal({ view: null })
    expect(vm.live_refresh_row_soon).toHaveBeenCalledWith(item)
  })

  it("refreshes the row for another screen's change, or another user's", () => {
    const { vm, signal } = list()
    signal({ view: 'popped-out-list' })
    signal({ own: false, by: 'someone', view: 'their-list' })
    expect(vm.live_refresh_row_soon).toHaveBeenCalledTimes(2)
  })

  it('skips its own change: it updated itself from the response', () => {
    const { vm, signal } = list()
    signal({ view: 'list-1' })
    expect(vm.live_refresh_row_soon).not.toHaveBeenCalled()
  })

  it('still takes its own "related" signal: only the server recounts the parent row', () => {
    const { vm, signal } = list()
    signal({ view: 'list-1', action: 'related' })
    expect(vm.live_refresh_row_soon).toHaveBeenCalledOnce()
  })

  it('warns an open edit form when the record changes elsewhere, instead of refreshing it', () => {
    const { vm, item, signal } = list({ _panel_: { lock_version: 3, conflict: false } })
    signal({ view: null })
    expect(item._panel_.conflict).toBe(true)
    expect(vm.live_refresh_row_soon).not.toHaveBeenCalled()
  })

  it("ignores other models, and a 'related' signal for a row not on this page", () => {
    const { vm, signal } = list()
    signal({ model: 'Project' })
    signal({ id: 'elsewhere', action: 'related' })
    expect(vm.live_refresh_row_soon).not.toHaveBeenCalled()
    expect(vm.live_list_changed).not.toHaveBeenCalled()
  })
})
