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

describe('VsAuthentication single sign-on code', () => {
  const dialog = (reply) => {
    const calls = []
    const http = (config) => { calls.push(config); return reply }
    return { calls, ctx: { urls: { session: '/en/sessions' }, otp: '123456', sso_code: true, sso: { prompt: false }, message: '', visible: true, retry: null,
      $http: http, $transport: { reconnect: vi.fn() }, $i18n: { translate: (scope, key, fallback) => fallback } } }
  }

  it('sends the code to the waiting sign-in, and closes once signed in', async () => {
    const { calls, ctx } = dialog(Promise.resolve({ data: { login: 'ana' } }))
    ctx.retry = { target: { dispatchEvent: vi.fn() } }                       // (the request that opened the dialog: sent again)
    VsAuthentication.methods.sso_sign_in.call(ctx)
    await new Promise((r) => setTimeout(r, 0))
    expect(calls[0]).toMatchObject({ method: 'POST', url: '/en/sessions/sso_code', vsTransport: 'http', data: { otp: '123456' } })
    expect(ctx.sso_code).toBe(false)
    expect(ctx.visible).toBe(false)
    expect(ctx.$transport.reconnect).toHaveBeenCalled()
    expect(ctx.retry.target.dispatchEvent).toHaveBeenCalled()
  })

  it('a wrong code says so and asks again; nothing waiting any more starts over', async () => {
    const wrong = dialog(Promise.reject({ response: { status: 424 } }))
    VsAuthentication.methods.sso_sign_in.call(wrong.ctx)
    await new Promise((r) => setTimeout(r, 0))
    expect(wrong.ctx.message).toBe('Invalid one time password')
    expect(wrong.ctx.sso_code).toBe(true)
    const expired = dialog(Promise.reject({ response: { status: 408 } }))
    VsAuthentication.methods.sso_sign_in.call(expired.ctx)
    await new Promise((r) => setTimeout(r, 0))
    expect(expired.ctx.sso_code).toBe(false)
    expect(expired.ctx.sso.prompt).toBe(true)
  })

  it('submitting with the code step open sends the code', () => {
    const ctx = { sso_code: true, otp: '1', sso_sign_in: vi.fn(), $refs: {} }
    VsAuthentication.methods.check_inputs.call(ctx)
    expect(ctx.sso_sign_in).toHaveBeenCalled()
  })
})

describe('VsAuthentication single sign-on providers', () => {
  const parse = (value) => VsAuthentication.methods.sso_providers.call({ sso_providers: VsAuthentication.methods.sso_providers }, value)

  it('reads the providers the server lists, each with its link text', () => {
    const json = JSON.stringify([ { key: 'corp', url: '/en/sessions/sso?provider=corp', label: 'Microsoft' }, { key: 'g', url: '/en/sessions/sso?provider=g', label: 'Google' } ])
    expect(parse(json).map((p) => p.label)).toEqual([ 'Microsoft', 'Google' ])
    expect(parse('[]')).toEqual([])
    expect(parse(null)).toEqual([])
    expect(parse('/en/sessions/sso')).toEqual([ { url: '/en/sessions/sso' } ])  // (one URL, as servers sent before)
  })
})

