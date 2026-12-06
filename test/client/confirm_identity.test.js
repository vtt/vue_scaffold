// Confirm it's you, in the open dialog (the profile): before connecting a
// sign-in method, and before a first password. The form keeps its values
// while the step shows; confirmed, the page opens (or the form is sent
// again); cancelled, nothing happens.
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import VsDialog from '../../frontend/components/VsDialog.vue'
import { createGlobals } from '../../frontend/globals'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const { $util } = createGlobals()
const dialog = { label: 'Confirm it\'s you', text: 'Enter your password to go on.', password: true, password_label: 'Password',
                 confirm_label: 'Confirm', cancel_label: 'Cancel', providers: [] }
const connect = { label: 'Connect single sign-on: Google', href: '/en/login/sso?link=1&provider=google', confirm: '/en/sessions/confirm', return_here: true, aside: true }

function open(http, buttons = [ connect ]) {
  const components = [ { column: 'name', ui: 'string', value: 'Typed name', options: {}, validated: true } ]
  return mount(VsDialog, {
    props: { data: { label: 'Update (Member)', components, buttons } },
    global: { mocks: { $i18n: { translate: (s, k, f) => f }, $util, $http: http }, stubs: { 'vs-input': true } }
  })
}

describe("Confirm it's you", () => {
  let assign
  beforeEach(() => {
    assign = vi.fn()
    Object.defineProperty(window, 'location', { value: { pathname: '/en/projects', search: '', assign }, writable: true })
  })

  it('goes straight on when the session was signed in or confirmed lately', async () => {
    const http = vi.fn().mockResolvedValue({ data: { confirmed: true } })
    const wrapper = open(http)
    await wrapper.find('.vs-dialog-aside button').trigger('click')
    await flushPromises()
    expect(http.mock.calls[0][0]).toMatchObject({ method: 'POST', url: '/en/sessions/confirm', vsTransport: 'http' })
    expect(assign).toHaveBeenCalledWith('/en/login/sso?link=1&provider=google&return_to=%2Fen%2Fprojects')
  })

  it('asks the password in place of the form, says when it is wrong, then goes on', async () => {
    const http = vi.fn()
      .mockResolvedValueOnce({ data: { confirmed: false, dialog } })
      .mockRejectedValueOnce({ response: { data: { error: 'The password is wrong' } } })
      .mockResolvedValueOnce({ data: { confirmed: true } })
    http.indicator = null
    const wrapper = open(http)
    await wrapper.find('.vs-dialog-aside button').trigger('click')
    await flushPromises()
    expect(wrapper.find('.modal-card-title').text()).toBe("Confirm it's you")
    expect(wrapper.find('.vs-dialog-confirm input[type=password]').exists()).toBe(true)
    await wrapper.find('.vs-dialog-confirm input').setValue('wrong')
    await wrapper.find('.modal-card-foot .is-link').trigger('click')
    await flushPromises()
    expect(wrapper.find('.vs-dialog-confirm .help').text()).toBe('The password is wrong')
    expect(assign).not.toHaveBeenCalled()
    await wrapper.find('.vs-dialog-confirm input').setValue('right')
    await wrapper.find('.modal-card-foot .is-link').trigger('click')
    await flushPromises()
    expect(http.mock.calls[2][0].data).toMatchObject({ password: 'right' })
    expect(assign).toHaveBeenCalled()
    expect(wrapper.find('.vs-dialog-confirm').exists()).toBe(false)
    expect(wrapper.props('data').components[0].value).toBe('Typed name') // (the form kept)
  })

  it('cancelled: back to the form, nothing opened', async () => {
    const http = vi.fn().mockResolvedValue({ data: { confirmed: false, dialog } })
    const wrapper = open(http)
    await wrapper.find('.vs-dialog-aside button').trigger('click')
    await flushPromises()
    const cancel = wrapper.findAll('.modal-card-foot button').find((b) => b.text() === 'Cancel')
    await cancel.trigger('click')
    expect(wrapper.find('.vs-dialog-confirm').exists()).toBe(false)
    expect(wrapper.find('.modal-card-title').text()).toBe('Update (Member)')
    expect(assign).not.toHaveBeenCalled()
  })

  it('without a password: the accounts connected before, each a page', async () => {
    const providers = [ { label: 'Continue with Microsoft', icon: '/m.svg', href: '/en/login/sso?confirm=1&return_to=x' } ]
    const http = vi.fn().mockResolvedValue({ data: { confirmed: false, dialog: { ...dialog, password: false, providers } } })
    const wrapper = open(http)
    await wrapper.find('.vs-dialog-aside button').trigger('click')
    await flushPromises()
    expect(wrapper.find('.vs-dialog-confirm input').exists()).toBe(false)
    const link = wrapper.find('.vs-dialog-confirm-providers a')
    expect(link.attributes('href')).toBe('/en/login/sso?confirm=1&return_to=x')
    expect(link.text()).toBe('Continue with Microsoft')
  })

  it('a button to anything but a page of this site goes nowhere', async () => {
    const http = vi.fn()
    const wrapper = open(http, [ { label: 'Bad', href: 'javascript:alert(1)', aside: true }, { label: 'Away', href: '//evil.example', aside: true } ])
    for (const button of wrapper.findAll('.vs-dialog-aside button')) await button.trigger('click')
    await flushPromises()
    expect(assign).not.toHaveBeenCalled()
  })

  it('a first password refused for want of a confirmation: confirmed, the form is sent again', async () => {
    const update = { label: 'Update', method: 'PUT', url: '/en/users/1', primary: true }
    const http = vi.fn()
      .mockRejectedValueOnce({ response: { data: { errors: { password: [ "To set a password, confirm it's you first" ] }, _confirm_: '/en/sessions/confirm' } } })
      .mockResolvedValueOnce({ data: { confirmed: true } })
      .mockResolvedValueOnce({ data: {} })
    const wrapper = open(http, [ update ])
    await wrapper.find('.modal-card-foot button').trigger('click')
    await flushPromises()
    expect(http.mock.calls.length).toBe(3)
    expect(http.mock.calls[2][0]).toMatchObject({ method: 'PUT', url: '/en/users/1' })
    expect(http.mock.calls[2][0].data).toMatchObject({ name: 'Typed name' })
  })
})
