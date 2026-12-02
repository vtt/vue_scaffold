// The list editor of an array column (VsInputArray) and its tags (VsOutputArray).
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { nextTick } from 'vue'
import { createGlobals } from '../../frontend/globals'
import VsInputArray from '../../frontend/components/inputs/VsInputArray.vue'
import VsOutputArray from '../../frontend/components/outputs/VsOutputArray.vue'

// the moves and release of a drag reach the window (wherever the pointer goes)
const pointer = async (type, clientY = 0) => { const e = new Event(type); e.clientY = clientY; window.dispatchEvent(e); await Promise.resolve() }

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

  it('drags an item by its grip to another place, sending the order when let go', async () => {
    const w = editor({ value: [ 'a', 'b', 'c', 'd' ] })
    // rows 40px high, one under the other (as a browser lays them out)
    w.findAll('.vs-input-array-item').forEach((row, i) => { row.element.getBoundingClientRect = () => ({ top: i * 40, height: 40 }) })
    const grip = w.findAll('.vs-input-array-handle')[0]
    await grip.trigger('pointerdown', { pointerId: 1 })
    await pointer('pointermove', 45)   // not yet past the middle of b (60)
    expect(items(w)).toEqual([ 'a', 'b', 'c', 'd' ])
    await pointer('pointermove', 65)   // past it
    expect(items(w)).toEqual([ 'b', 'a', 'c', 'd' ])
    await pointer('pointermove', 150)  // past the middle of d (140)
    expect(items(w)).toEqual([ 'b', 'c', 'd', 'a' ])
    expect(w.emitted('input')).toBeUndefined()           // not until let go
    await pointer('pointermove', 5)    // back to the top
    await pointer('pointerup')
    expect(sent(w)).toEqual([ 'a', 'b', 'c', 'd' ])
  })

  it('has no grips with one item, or while disabled', () => {
    expect(editor({ value: [ 'a' ] }).findAll('.vs-input-array-handle')).toHaveLength(0)
    expect(editor({ value: [ 'a', 'b' ], options: { disabled: true } }).findAll('.vs-input-array-handle')).toHaveLength(0)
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
