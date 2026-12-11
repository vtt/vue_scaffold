// Add a passkey, from the profile: the browser's ceremony (frontend/passkeys.js);
// added, the profile again in the same dialog (its passkeys with the new one)
// and how it went said under the sign-in methods. Never a second dialog over
// it, never closed and left waiting; cancelled on the device: as it was.
import { describe, it, expect, vi, beforeEach } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))
const register = vi.fn()
vi.mock('../../frontend/passkeys.js', () => ({ passkeysSupported: () => true, passkeyRegister: (...args) => register(...args) }))

const { default: VsDialog } = await import('../../frontend/components/VsDialog.vue')
const { createGlobals } = await import('../../frontend/globals')
const { $util } = createGlobals()

const add = { label: 'Add a passkey', aside: true, kind: 'passkey-add', confirm: '/en/sessions/confirm', return_to: '/en/users/profile',
              passkey: { options: '/en/sessions/passkey_register_options', register: '/en/sessions/passkey_register', added: 'Passkey added.', failed: 'Not added.', unsupported: 'No passkeys here.' } }

function open(http) {
  return mount(VsDialog, {
    props: { data: { label: 'Update (Member)', components: [], buttons: [ add ], aside_label: 'Sign-in methods' } },
    global: { mocks: { $i18n: { translate: (s, k, f) => f }, $util, $http: http, $dialog: { alert: vi.fn() } }, stubs: { 'vs-input': true } }
  })
}

describe('Add a passkey', () => {
  beforeEach(() => {
    register.mockReset()
    Object.defineProperty(window, 'location', { value: { pathname: '/en/users/profile', search: '', reload: vi.fn(), assign: vi.fn() }, writable: true })
  })

  it('added: the profile again in this dialog, saying so; not closed', async () => {
    register.mockResolvedValue({ status: 200, data: { passkeys: [ { id: 'p1' } ] } })
    const http = vi.fn().mockResolvedValue({ data: {} })
    const wrapper = open(http)
    await wrapper.find('.vs-aside-passkey-add').trigger('click')
    await flushPromises()
    expect(http).toHaveBeenCalledWith({ method: 'GET', url: '/en/users/profile' })
    expect(wrapper.emitted('close')).toBeUndefined()
    expect(wrapper.find('.vs-dialog-aside-message').text()).toBe('Passkey added.')
  })

  it('refused: said in the dialog; cancelled on the device: as it was', async () => {
    register.mockResolvedValueOnce({ status: 422, data: { error: 'Already added.' } }).mockResolvedValueOnce({ status: 0, data: {} })
    const http = vi.fn()
    const wrapper = open(http)
    await wrapper.find('.vs-aside-passkey-add').trigger('click')
    await flushPromises()
    expect(wrapper.find('.vs-dialog-aside-message').text()).toBe('Already added.')
    expect(http).not.toHaveBeenCalled()
    await wrapper.find('.vs-aside-passkey-add').trigger('click')
    await flushPromises()
    expect(wrapper.emitted('close')).toBeUndefined()
  })
})
