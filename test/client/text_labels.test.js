// What users typed (a name in a dialog's title, a record's label) shows as
// text: escaped, never turned into elements (VueScaffold::SafeHtml keeps it
// as typed).
import { describe, it, expect, vi } from 'vitest'
import { mount } from '@vue/test-utils'
import VsDialog from '../../frontend/components/VsDialog.vue'
import { createGlobals } from '../../frontend/globals'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const { $util } = createGlobals()
const label = 'Update (<div class="modal is-active">Session expired</div>)'
const mocks = { $i18n: { translate: (s, k, f) => f }, $util }

describe('what users typed shows as text', () => {
  it("a message's title", () => {
    const wrapper = mount(VsDialog, { props: { data: { label, text: 'x', css_class: 'is-info' } }, global: { mocks } })
    const title = wrapper.find('.message-header p')
    expect(title.text()).toBe(label)
    expect(title.element.children.length).toBe(0) // no element made of it
  })

  it("a form dialog's title (the profile: the user's name)", () => {
    const wrapper = mount(VsDialog, { props: { data: { label, components: [] } }, global: { mocks, stubs: { 'vs-input': true } } })
    const title = wrapper.find('.modal-card-title')
    expect(title.text()).toBe(label)
    expect(title.element.children.length).toBe(0)
  })
})
