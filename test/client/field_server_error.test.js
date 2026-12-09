// A field the server refused (a password too simple: its error shown, and
// options.input holding it invalid): a new value clears both, so the form
// can be sent again; the same value keeps them.
import { describe, it, expect, vi } from 'vitest'
import { mount } from '@vue/test-utils'
import VsInput from '../../frontend/components/VsInput.vue'
import VsInputPassword from '../../frontend/components/inputs/VsInputPassword.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

describe('a field the server refused', () => {
  it('is valid again once its value changes', () => {
    const options = { error: 'Too simple', input: true }
    const vm = { value: 'test', options, container: { components: [] }, $emit: vi.fn() }
    VsInput.methods.input.call(vm, 'test')
    expect(options).toEqual({ error: 'Too simple', input: true }) // (the same value: still refused)
    VsInput.methods.input.call(vm, 'testing123')
    expect(options.error).toBe(null)
    expect(options.input).toBe(false)
  })

  it('shows as valid (no red outline) once cleared', async () => {
    const options = { error: 'Too simple', input: true, minlength: 8 }
    const wrapper = mount(VsInputPassword, { props: { column: 'password', label: 'Password', options, value: 'testing123', container: { components: [] } }, global: { mocks: { $i18n: { translate: (_a, _b, d) => d } } } })
    expect(wrapper.find('input').classes()).toContain('is-danger')
    options.error = null
    options.input = false
    await wrapper.setProps({ options: { ...options } })
    expect(wrapper.find('input').classes()).toContain('is-success')
  })
})
