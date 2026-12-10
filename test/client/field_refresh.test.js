// A field others depend on (a polymorphic type and its record select): a
// change asks the form's path for the dependents again, with the form's own
// parameters (the nesting it was opened in); a refusal stops their waiting.
import { describe, it, expect, vi } from 'vitest'
import { flushPromises } from '@vue/test-utils'
import { reactive } from 'vue'
import VsInput from '../../frontend/components/VsInput.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

function form(answer) {
  const type = { column: 'commentable_type', value: null, options: { column: 'commentable_type', dependencies: [ 'commentable' ] } }
  const record = { column: 'commentable', value: null, options: { column: 'commentable_id', select: [] } }
  const container = reactive({ path: '/en/comments/new', refresh_params: { _nesting_: { parent: 'VueScaffold::User', parent_id: 'u1', association: 'comments' } }, components: [ type, record ] })
  const vm = { value: null, options: container.components[0].options, container, $emit: vi.fn(), $axios: vi.fn(answer) }
  return { vm, record: container.components[1] }
}

describe('VsInput dependent fields', () => {
  it('refreshes them with the form\'s nesting, and takes their new options', async () => {
    const { vm, record } = form(() => Promise.resolve({ data: { _panel_: { components: [ { column: 'commentable', options: { column: 'commentable_id', select: [ [ 'p1', 'Apollo' ] ], is_loading: false } } ] } } }))
    VsInput.methods.input.call(vm, 'Project')
    expect(record.options.is_loading).toBe(true)
    const request = vm.$axios.mock.calls[0][0]
    expect(request.url).toBe('/en/comments/new')
    expect(request.params._nesting_).toEqual({ parent: 'VueScaffold::User', parent_id: 'u1', association: 'comments' })
    expect(request.params._refresh_).toBeDefined()
    expect(JSON.parse(request.params._only_)).toEqual([ 'commentable' ]) // (those fields alone, not the whole form)
    await flushPromises()
    expect(record.options).toMatchObject({ select: [ [ 'p1', 'Apollo' ] ], is_loading: false })
  })

  it('stops their loading when the refresh fails', async () => {
    const { vm, record } = form(() => Promise.reject(new Error('403')))
    VsInput.methods.input.call(vm, 'Project')
    await flushPromises()
    expect(record.options.is_loading).toBe(false)
  })
})
