// A form's Save (VsPanel.click): disabled fields stay out of what is sent,
// unless marked submit (Admin, unticked and disabled for an immutable user:
// its false must reach the server).
import { describe, it, expect, vi } from 'vitest'
import VsPanel from '../../frontend/components/VsPanel.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

describe('VsPanel save', () => {
  it('sends a disabled field only when it is marked submit', () => {
    const $http = vi.fn(() => new Promise(() => {}))
    $http.indicator = null
    const vm = {
      vsid: 'p1', marks: {}, $http, $emit: vi.fn(),
      data: { components: [
        { column: 'login', value: 'kiosk', options: {} },
        { column: 'admin', value: false, options: { disabled: true, submit: true } },
        { column: 'secret', value: 'x', options: { disabled: true } }
      ] }
    }
    VsPanel.methods.click.call(vm, { primary: true, method: 'PUT', url: '/en/users/1' }, {})
    expect($http.mock.calls[0][0].data).toEqual({ login: 'kiosk', admin: false })
  })

  it('shows errors of no field here (the database refused the record) in a dialog; the others under their fields', async () => {
    const refusal = { response: { data: { errors: { name: [ 'has already been taken' ], base: [ 'It is still used by badges' ], project_id: [ 'Does not exist' ] } } } }
    const $http = vi.fn(() => Promise.reject(refusal))
    $http.indicator = null
    const alert = vi.fn()
    const name = { column: 'name', value: 'Gold', options: {} }
    const vm = {
      vsid: 'p1', marks: {}, $http, $emit: vi.fn(), $nextTick: vi.fn(), show_first_error: vi.fn(),
      $dialog: { alert }, $i18n: { translate: (c, k, fallback) => fallback },
      data: { components: [ name ] }
    }
    VsPanel.methods.click.call(vm, { primary: true, method: 'POST', url: '/en/badges' }, {})
    await new Promise((resolve) => setTimeout(resolve, 0))
    expect(name.options.error).toBe('has already been taken')
    expect(alert).toHaveBeenCalledWith('Not saved', 'It is still used by badges<br>project_id: Does not exist', 'is-danger')
  })
})

describe('VsPanel groups', () => {
  it('a panel without groups shows its fields in one group (the recycle bin sent none, and the panel stayed empty)', () => {
    const groups = VsPanel.computed.groups.call({ data: { components: [ { column: 'name', options: {} }, { column: 'budget', options: {} } ] } })
    expect(groups.map((g) => g.components.map((c) => c.column))).toEqual([ [ 'name', 'budget' ] ])
  })
})
