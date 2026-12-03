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
})
