// The login dialog (VsAuthentication): its "Reset your password" link follows
// the session_reset_password_enabled setting, and a reset refused because it
// was turned off shows why.
import { describe, it, expect, vi } from 'vitest'
import VsAuthentication from '../../frontend/components/VsAuthentication.vue'

vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))
vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))

const vm = (settings) => ({ $util: { shared: { settings } }, $i18n: { translate: (scope, key, fallback) => fallback } })

describe('VsAuthentication password reset', () => {
  it('offers the reset unless the setting turns it off', () => {
    expect(VsAuthentication.computed.reset_enabled.call(vm({}))).toBe(true)
    expect(VsAuthentication.computed.reset_enabled.call(vm({ session_reset_password_enabled: true }))).toBe(true)
    expect(VsAuthentication.computed.reset_enabled.call(vm({ session_reset_password_enabled: false }))).toBe(false)
  })

  it('a reset refused (403) says it is turned off; other failures are not that', () => {
    const refused = (status) => VsAuthentication.methods.reset_refused.call(vm({}), { response: { status } })
    expect(refused(403)).toBe('Password reset is turned off. Please ask an administrator.')
    expect(refused(406)).toBeNull()
  })
})
