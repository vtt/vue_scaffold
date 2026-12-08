// A select's cell: the label of its value (an object or [ value, label ]
// pairs); a value it doesn't list (a label sent already: a permission's
// name) shown as sent, never blank
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import VsOutputSelect from '../../frontend/components/outputs/VsOutputSelect.vue'

const cell = (value, select) => mount(VsOutputSelect, { props: { data: { value }, options: { select } } }).text()

describe('select output', () => {
  it('shows the label of its value', () => {
    expect(cell('create', { create: 'Create', read: 'Read' })).toBe('Create')
    expect(cell(2, [ [ 1, 'Manager' ], [ 2, 'Admin' ] ])).toBe('Admin')
  })
  it('shows a value it does not list as sent', () => {
    expect(cell('Create', { create: 'Create' })).toBe('Create')
    expect(cell('Other', [ [ 1, 'Manager' ] ])).toBe('Other')
    expect(cell('plain', undefined)).toBe('plain')
  })
})
