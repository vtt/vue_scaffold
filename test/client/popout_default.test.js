// Where a row's nested list or form opens (VsScaffold.popout_default): in a
// window unless the panel_popout setting is false, on every screen size (on
// phones and tablets the window fills the screen).
import { describe, it, expect, vi } from 'vitest'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const popout = (settings, width) => {
  window.innerWidth = width
  return VsScaffold.methods.popout_default.call({ $util: { shared: { settings } } })
}

describe('VsScaffold popout_default', () => {
  it('follows panel_popout on any screen', () => {
    for (const width of [ 1920, 390 ]) {
      expect(popout({ panel_popout: true }, width)).toBe(true)
      expect(popout({}, width)).toBe(true) // the default
      expect(popout({ panel_popout: false }, width)).toBe(false)
    }
  })
})
