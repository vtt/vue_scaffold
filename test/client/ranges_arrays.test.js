// Ranges (from, to, either open) and typed array items (pickers, a select
// of an enum's values, formats checked per item).
process.env.TZ = 'America/Chicago'
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { createGlobals } from '../../frontend/globals'
import { formatRange } from '../../frontend/ranges'
import VsInputRange from '../../frontend/components/inputs/VsInputRange.vue'
import VsOutputRange from '../../frontend/components/outputs/VsOutputRange.vue'
import VsInputArray from '../../frontend/components/inputs/VsInputArray.vue'
import VsOutputArray from '../../frontend/components/outputs/VsOutputArray.vue'
import VsOutputDecimal from '../../frontend/components/outputs/VsOutputDecimal.vue'

const { $util, $i18n } = createGlobals()
const global = { config: { globalProperties: { $util, $i18n } } }

describe('ranges.js', () => {
  it('reads as 1 – 10, from 5, until 10, and says when the end is excluded', () => {
    expect(formatRange('integer', { from: 1, to: 10 })).toBe('1 – 10')
    expect(formatRange('integer', { from: 5, to: null })).toBe('from 5')
    expect(formatRange('integer', { from: null, to: 10 })).toBe('until 10')
    expect(formatRange('decimal', { from: '1.5', to: '3', exclusive: true })).toBe('1.5 – 3 (end excluded)')
    expect(formatRange('date', { from: '2026-01-05', to: null })).toBe('from ' + new Date(2026, 0, 5).toLocaleDateString())
    expect(formatRange('integer', null)).toBe('')
  })
})

describe('VsInputRange', () => {
  const field = (options, value) => mount(VsInputRange, { props: { label: 'Ages', column: 'ages', options, value }, global })

  it('two fields of the bounds type; either blank is open', async () => {
    const w = field({ range_of: 'integer' }, { from: 1, to: 10, exclusive: false })
    const [ from, to ] = w.findAll('input[type="number"]')
    expect([ from.element.value, to.element.value ]).toEqual([ '1', '10' ])
    to.element.value = ''
    await to.trigger('input')
    expect(w.emitted('input').at(-1)).toEqual([ { from: '1', to: null, exclusive: false } ])
    from.element.value = ''
    await from.trigger('input')
    expect(w.emitted('input').at(-1)).toEqual([ null ])
  })

  it('date-times in local time, sent as the moment; the end can be excluded', async () => {
    const w = field({ range_of: 'datetime' }, { from: '2026-01-05T16:00:00.000Z', to: null })
    const [ from, to ] = w.findAll('input[type="datetime-local"]')
    expect(from.element.value).toBe('2026-01-05T10:00')
    to.element.value = '2026-01-06T10:00'
    await to.trigger('input')
    await w.find('input[type="checkbox"]').setValue(true)
    expect(w.emitted('input').at(-1)).toEqual([ { from: '2026-01-05T16:00:00.000Z', to: '2026-01-06T16:00:00.000Z', exclusive: true } ])
  })

  it('an end before the start is refused as typed; discrete ranges have no excluded end', async () => {
    const w = field({ range_of: 'integer' }, { from: 10, to: 1 })
    expect(w.text()).toContain('The end comes before the start')
    expect(w.emitted('validation').at(-1)).toEqual([ false ])
    expect(w.find('input[type="checkbox"]').exists()).toBe(false)
  })

  it('the list cell reads it', () => {
    expect(mount(VsOutputRange, { props: { data: { value: { from: 1, to: null } }, options: { range_of: 'integer' } }, global }).text()).toBe('from 1')
  })
})

describe('VsInputArray typed items', () => {
  const field = (options, value) => mount(VsInputArray, { props: { label: 'L', column: 'c', options, value }, global })

  it('dates get date pickers; date-times local pickers, sent as moments', async () => {
    expect(field({ array_of: 'date' }, [ '2026-01-05' ]).find('input').attributes('type')).toBe('date')
    const w = field({ array_of: 'datetime' }, [ '2026-01-05T16:00:00.000Z' ])
    const input = w.find('input')
    expect([ input.attributes('type'), input.element.value ]).toEqual([ 'datetime-local', '2026-01-05T10:00' ])
    input.element.value = '2026-01-06T10:00'
    await input.trigger('input')
    expect(w.emitted('input').at(-1)).toEqual([ [ '2026-01-06T16:00:00.000Z' ] ])
  })

  it("an enum's items are selects of its values; a value not among them is invalid", () => {
    const select = { sad: 'Sad', happy: 'Happy' }
    const w = field({ array_of: 'select', select, strict_select: true }, [ 'happy' ])
    expect(w.findAll('select option').map((o) => o.text())).toEqual([ '', 'Sad', 'Happy' ])
    expect(w.emitted('validation').at(-1)).toEqual([ true ])
    expect(field({ array_of: 'select', select, strict_select: true }, [ 'glum' ]).emitted('validation').at(-1)).toEqual([ false ])
  })

  it('each item is checked: its format, length, limits', () => {
    expect(field({ array_of: 'string', format: 'inet' }, [ '10.0.0.1', '10.0.0.300' ]).emitted('validation').at(-1)).toEqual([ false ])
    expect(field({ array_of: 'string', maxlength: 3 }, [ 'abcd' ]).emitted('validation').at(-1)).toEqual([ false ])
    expect(field({ array_of: 'integer', maximum: 10 }, [ '11' ]).emitted('validation').at(-1)).toEqual([ false ])
    expect(field({ array_of: 'integer', maximum: 10 }, [ '9' ]).emitted('validation').at(-1)).toEqual([ true ])
  })

  it('the list cell shows dates and labels', () => {
    const cell = (options, value) => mount(VsOutputArray, { props: { data: { value }, options }, global }).findAll('.tag').map((t) => t.text())
    expect(cell({ array_of: 'select', select: { happy: 'Happy' } }, [ 'happy' ])).toEqual([ 'Happy' ])
    expect(cell({ array_of: 'date' }, [ '2026-01-05' ])).toEqual([ new Date(2026, 0, 5).toLocaleDateString() ])
  })
})

describe('VsOutputDecimal', () => {
  it('shows its decimal places (it rounded to 2 first)', () => {
    const cell = (value, precision) => mount(VsOutputDecimal, { props: { data: { value }, options: { precision } }, global }).text()
    expect([ cell('1.2346', 3), cell('2', 2), cell('7.6', 0) ]).toEqual([ '1.235', '2.00', '8' ])
  })
})
