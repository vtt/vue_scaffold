// The login dialog (VsAuthentication): its "Reset your password" link follows
// the session_reset_password_enabled setting, and a reset refused because it
// was turned off shows why.
import { describe, it, expect, vi } from 'vitest'
import VsAuthentication from '../../frontend/components/VsAuthentication.vue'

vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))
vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))

const vm = (settings) => ({ $util: { shared: { settings } }, $i18n: { translate: (scope, key, fallback) => fallback } })

// a plain context with the dialog's own sign-in ending ("Stay signed in on
// this device?" first, when the server offers it), as the component has them
const withEnding = (ctx) => Object.assign(ctx, { remember: { visible: false, url: null, days: 0 } },
  ...[ 'signed_in', 'answer_remember', 'finish_sign_in' ].map((name) => ({ [name]: VsAuthentication.methods[name].bind(ctx) })))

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
    return { calls, ctx: withEnding({ urls: { session: '/en/sessions' }, otp: '123456', sso_code: true, sso: { prompt: false }, message: '', visible: true, retry: null,
      $http: http, $transport: { reconnect: vi.fn() }, $i18n: { translate: (scope, key, fallback) => fallback } }) }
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


describe('VsAuthentication sign-in', () => {
  const dialog = (reply) => {
    const calls = []
    const http = (config) => { calls.push(config); return reply }
    return { calls, ctx: withEnding({ urls: { session: '/en/sessions' }, login: 'ana', password: 'the-password', otp: '', otp_secret: '', otp_setup: false, enabled_otp: false,
      message: '', visible: true, retry: null, $refs: {}, $nextTick: (f) => f(),
      $http: http, $transport: { reconnect: vi.fn() }, $i18n: { translate: (scope, key, fallback) => fallback } }) }
  }
  const settle = () => new Promise((r) => setTimeout(r, 0))

  it('signed in: the password is not kept (a later timeout would send it again with one click)', async () => {
    const { ctx } = dialog(Promise.resolve({ data: { login: 'ana' } }))
    ctx.retry = { target: { dispatchEvent: vi.fn() } }
    VsAuthentication.methods.sign_in.call(ctx)
    await settle()
    expect(ctx.password).toBe('')
    expect(ctx.visible).toBe(false)
  })

  it('a one-time password the site requires (428): its secret shown, then the code sent with the password', async () => {
    const { calls, ctx } = dialog(Promise.reject({ response: { status: 428, data: { login: 'ana', otp_secret: 'ABCDEFGHIJKLMNOP' } } }))
    VsAuthentication.methods.sign_in.call(ctx)
    await settle()
    expect(ctx.otp_setup).toBe(true)
    expect(ctx.enabled_otp).toBe(true)
    expect(ctx.otp_secret).toBe('ABCDEFGHIJKLMNOP')
    expect(ctx.password).toBe('the-password')                                  // (still needed: sent again with the code)
    const next = dialog(Promise.resolve({ data: { login: 'ana' } }))
    Object.assign(next.ctx, { otp: '123456', otp_setup: true, otp_secret: 'ABCDEFGHIJKLMNOP' })
    next.ctx.retry = { target: { dispatchEvent: vi.fn() } }
    VsAuthentication.methods.sign_in.call(next.ctx)
    await settle()
    expect(next.calls[0].data).toEqual({ login: 'ana', password: 'the-password', otp: '123456' })
    expect([ next.ctx.password, next.ctx.otp, next.ctx.otp_secret, next.ctx.otp_setup ]).toEqual([ '', '', '', false ])
  })

  it('after a single sign-on, a required one-time password: the secret is fetched first', async () => {
    const { calls, ctx } = dialog(Promise.reject({ response: { status: 428, data: { login: 'ana', otp_secret: 'SECRETSECRET' } } }))
    Object.assign(ctx, { sso_code: true, login: '' })
    VsAuthentication.methods.sso_setup.call(ctx)
    await settle()
    expect(calls[0]).toMatchObject({ method: 'POST', url: '/en/sessions/sso_code', data: {} })
    expect([ ctx.otp_secret, ctx.login, ctx.sso_code ]).toEqual([ 'SECRETSECRET', 'ana', true ])
  })

  it("a new password the site's rules refuse (422) says why", async () => {
    const { ctx } = dialog(Promise.reject({ response: { status: 422, data: { error: 'Too simple: At least 8 characters, with letters and digits' } } }))
    Object.assign(ctx, { urls: { reset_password: '/en/sessions/reset_password' }, new_password: 'aaaaaaaa', $refs: { new_password: { focus: vi.fn() } } })
    VsAuthentication.methods.password_update.call(ctx)
    await settle()
    expect(ctx.message).toBe('Too simple: At least 8 characters, with letters and digits')
  })
})

describe('VsAuthentication trusts only this site', () => {
  it("lists providers whose sign-in starts at a page of this site; nothing else", () => {
    const providers = (value) => VsAuthentication.methods.sso_providers.call({ sso_providers: VsAuthentication.methods.sso_providers }, value)
    expect(providers([ { key: 'g', url: '/en/sessions/sso?provider=g' }, { key: 'x', url: 'https://evil.example/sso' }, { key: 'y', url: '//evil.example' } ]).map((p) => p.key)).toEqual([ 'g' ])
    expect(providers('/en/sessions/sso')).toEqual([ { url: '/en/sessions/sso' } ])
    expect(providers('https://evil.example/sso')).toEqual([])
  })
})

describe('VsAuthentication remembered device', () => {
  const ctx = () => ({ resuming: false, $transport: { reconnect: vi.fn() } })

  it('its session over, a remembered device signs in again (204): the socket reconnects, no dialog', async () => {
    const c = ctx()
    globalThis.fetch = vi.fn(() => Promise.resolve({ status: 204 }))
    expect(await VsAuthentication.methods.try_resume.call(c, '/en/admin/login/resume')).toBe(true)
    expect(globalThis.fetch).toHaveBeenCalledWith('/en/admin/login/resume', expect.objectContaining({ method: 'POST', credentials: 'same-origin' }))
    expect(c.$transport.reconnect).toHaveBeenCalled()
    expect(c.resuming).toBe(false)
  })

  it('none (401), no network, or a foreign URL: the dialog asks', async () => {
    const c = ctx()
    globalThis.fetch = vi.fn(() => Promise.resolve({ status: 401 }))
    expect(await VsAuthentication.methods.try_resume.call(c, '/en/admin/login/resume')).toBe(false)
    globalThis.fetch = vi.fn(() => Promise.reject(new Error('offline')))
    expect(await VsAuthentication.methods.try_resume.call(c, '/en/admin/login/resume')).toBe(false)
    globalThis.fetch = vi.fn()
    expect(await VsAuthentication.methods.try_resume.call(c, 'https://evil.example/resume')).toBe(false)
    expect(globalThis.fetch).not.toHaveBeenCalled()
    expect(c.$transport.reconnect).not.toHaveBeenCalled()
  })
})

describe('VsAuthentication "Stay signed in on this device?"', () => {
  const settle = () => new Promise((r) => setTimeout(r, 0))
  const meta = (url) => {
    document.querySelectorAll('meta[name="vs-session-remember"]').forEach((m) => m.remove())
    if (url) document.head.appendChild(Object.assign(document.createElement('meta'), { name: 'vs-session-remember', content: url }))
  }
  // answers: GET the offer; POST the answer (204)
  const dialog = (offer) => {
    const calls = []
    const http = (config) => { calls.push(config); return config.method === 'POST' ? Promise.resolve({ status: 204, data: '' }) : (offer instanceof Error ? Promise.reject(offer) : Promise.resolve({ data: offer })) }
    return { calls, ctx: withEnding({ message: 'x', visible: true, retry: { target: { dispatchEvent: vi.fn() } }, $http: http, $transport: { reconnect: vi.fn() } }) }
  }

  it('offered: the question shown, the dialog stays open until it is answered; a yes posts remember=1, then on as before', async () => {
    meta('/en/login/remember')
    const { calls, ctx } = dialog({ offer: true, days: 30 })
    await ctx.signed_in()
    expect(calls[0]).toMatchObject({ url: '/en/login/remember', vsTransport: 'http' })
    expect(ctx.remember).toEqual({ visible: true, url: '/en/login/remember', days: 30 })
    expect(ctx.visible).toBe(true)
    expect(ctx.message).toBe('')
    expect(ctx.$transport.reconnect).not.toHaveBeenCalled()
    ctx.answer_remember(true)
    await settle()
    expect(calls[1]).toMatchObject({ method: 'POST', url: '/en/login/remember', vsTransport: 'http', data: { remember: '1' } })
    expect(ctx.remember.visible).toBe(false)
    expect(ctx.visible).toBe(false)
    expect(ctx.$transport.reconnect).toHaveBeenCalled()
    expect(ctx.retry.target.dispatchEvent).toHaveBeenCalled()
  })

  it('not now (or the dialog closed) posts remember=0, and goes on the same', async () => {
    meta('/en/login/remember')
    const { calls, ctx } = dialog({ offer: true, days: 30 })
    await ctx.signed_in()
    ctx.answer_remember(false)
    await settle()
    expect(calls[1].data).toEqual({ remember: '0' })
    expect(ctx.visible).toBe(false)
  })

  it('not offered, the offer failing, no meta tag, or not a path of this site: straight on, nothing posted', async () => {
    for (const [ url, offer ] of [ [ '/en/login/remember', { offer: false, days: 30 } ], [ '/en/login/remember', new Error('offline') ], [ null, null ], [ 'https://evil.example/remember', { offer: true } ] ]) {
      meta(url)
      const { calls, ctx } = dialog(offer)
      await ctx.signed_in()
      expect(calls.filter((c) => c.method === 'POST')).toEqual([])
      expect(ctx.remember.visible).toBe(false)
      expect(ctx.visible).toBe(false)
      expect(ctx.$transport.reconnect).toHaveBeenCalled()
      if (!url || url.startsWith('https:')) expect(calls).toEqual([])
    }
    meta(null)
  })
})
