// The list editor of an array column (VsInputArray) and its tags (VsOutputArray).
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { nextTick } from 'vue'
import { createGlobals } from '../../frontend/globals'
import VsInputArray from '../../frontend/components/inputs/VsInputArray.vue'
import VsOutputArray from '../../frontend/components/outputs/VsOutputArray.vue'

const { $util, $i18n } = createGlobals()
const global = { config: { globalProperties: { $util, $i18n } } }
const editor = (props) => mount(VsInputArray, { props: { label: 'Labels', column: 'labels', options: { array_of: 'string' }, ...props }, global, attachTo: document.body })
const items = (w) => w.findAll('.vs-input-array-item input').map((i) => i.element.value)
const sent = (w) => w.emitted('input').at(-1)[0]

describe('VsInputArray', () => {
  it('shows one field per item', () => {
    expect(items(editor({ value: [ 'urgent', 'review' ] }))).toEqual([ 'urgent', 'review' ])
    expect(items(editor({ value: null }))).toEqual([])
  })

  it('edits, adds (+ or Enter in an item) and removes items, passing the list on', async () => {
    const w = editor({ value: [ 'urgent' ] })
    const first = w.find('.vs-input-array-item input')
    first.element.value = 'urgent!'
    await first.trigger('input')
    expect(sent(w)).toEqual([ 'urgent!' ])
    await w.find('.vs-input-array-add').trigger('click')
    expect(items(w)).toEqual([ 'urgent!', '' ])
    expect(document.activeElement).toBe(w.findAll('.vs-input-array-item input')[1].element) // the new one, ready to type
    await w.findAll('.vs-input-array-item input')[0].trigger('keydown', { key: 'Enter' })
    expect(items(w)).toEqual([ 'urgent!', '', '' ])
    await w.findAll('.vs-input-array-item button')[1].trigger('click')
    expect(sent(w)).toEqual([ 'urgent!', '' ])
  })

  it('a required list needs one item filled in', async () => {
    const w = editor({ value: [ '' ], options: { required: true } })
    expect(w.emitted('validation').at(-1)).toEqual([ false ])
    await w.setProps({ value: [ 'done' ] })
    expect(w.emitted('validation').at(-1)).toEqual([ true ])
  })

  it('number items use number fields; in a batch edit it waits for Update', async () => {
    expect(editor({ value: [ 3 ], options: { array_of: 'integer' } }).find('.vs-input-array-item input').attributes('type')).toBe('number')
    const w = editor({ value: [ 'a' ], options: { batch: true } })
    expect(w.find('.vs-input-array-item input').attributes('disabled')).toBeDefined()
    await w.find('select').setValue('update')
    expect(w.find('.vs-input-array-item input').attributes('disabled')).toBeUndefined()
  })

  it('shows a value changed from outside', async () => {
    const w = editor({ value: [ 'a' ] })
    await w.setProps({ value: [ 'b', 'c' ] })
    expect(items(w)).toEqual([ 'b', 'c' ])
  })
})

describe('VsOutputArray', () => {
  it('shows the items as tags, nothing for none', () => {
    const tags = (value) => mount(VsOutputArray, { props: { data: { value }, options: {} }, global }).findAll('.tag').map((t) => t.text())
    expect(tags([ 'urgent', 'review' ])).toEqual([ 'urgent', 'review' ])
    expect(tags([])).toEqual([])
    expect(tags(null)).toEqual([])
  })
})
