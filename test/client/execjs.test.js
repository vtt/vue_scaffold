// A form's execjs snippet (vs_config create/update: execjs) runs with the
// scaffold component as `this`, as the docs say.
import { describe, it, expect, vi } from 'vitest'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

describe('VsScaffold execjs', () => {
  it('runs the snippet with the component as this', () => {
    const vm = { $emit: vi.fn() }
    VsScaffold.methods.run_execjs.call(vm, "this.$emit('close'); this.ran = true")
    expect(vm.$emit).toHaveBeenCalledWith('close')
    expect(vm.ran).toBe(true)
  })
})
