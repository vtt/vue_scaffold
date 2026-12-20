// Dates and times between the server and the browser's pickers
// (frontend/datetime.js) and the date/time input (VsInputDatetime), in a
// browser west of UTC, where the shifts show.
process.env.TZ = 'America/Chicago'
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { toInput, fromInput, display, displayParts } from '../../frontend/datetime'
import { createGlobals } from '../../frontend/globals'
import VsInputDatetime from '../../frontend/components/inputs/VsInputDatetime.vue'
import VsOutputDatetime from '../../frontend/components/outputs/VsOutputDatetime.vue'

describe('datetime.js', () => {
  it('a date-time is picked and shown in local time, and goes back as the moment it is', () => {
    expect(toInput('datetime', '2026-12-24T21:30:00.000Z')).toBe('2026-12-24T15:30') // 3:30 pm in Chicago
    expect(fromInput('datetime', '2026-12-25T09:15')).toBe('2026-12-25T15:15:00.000Z')
    expect(display('datetime', '2026-12-24T21:30:00.000Z')).toBe(new Date(2026, 11, 24, 15, 30).toLocaleString())
  })

  it('a date-time shown as its date and its time, each whole: never broken in three in a narrow column', () => {
    const at = new Date(2026, 11, 24, 15, 30)
    expect(displayParts('2026-12-24T21:30:00.000Z').join(' ')).toBe(at.toLocaleString())    // (the locale's own text, split before the time)
    expect(displayParts('2026-12-24T21:30:00.000Z')[1]).toBe(at.toLocaleTimeString())
    expect(displayParts('not a time')).toEqual([ 'not a time' ])
    expect(displayParts(null)).toEqual([])
    const cell = mount(VsOutputDatetime, { props: { data: { value: '2026-12-24T21:30:00.000Z' }, options: {} } })
    const parts = cell.findAll('span.vs-datetime-part').map((span) => span.text())
    expect(parts[1]).toBe(at.toLocaleTimeString())
    expect(parts[0]).toContain(at.toLocaleDateString())
    expect(cell.text()).toBe(`${parts[0]} ${parts[1]}`)                                    // (a space between: side by side where there's room)
    const date = mount({ extends: VsOutputDatetime, kind: 'date' }, { props: { data: { value: '2026-12-24' }, options: {} } })
    expect(date.findAll('span.vs-datetime-part')).toHaveLength(0)                          // (a date alone: one value, as before)
  })

  it('a date stays the same day (it was shown as the day before west of UTC)', () => {
    expect(toInput('date', '2026-12-24')).toBe('2026-12-24')
    expect(fromInput('date', '2026-12-24')).toBe('2026-12-24')
    expect(display('date', '2026-12-24')).toBe(new Date(2026, 11, 24).toLocaleDateString())
    expect(display('date', '2026-12-24')).toContain('24')
  })

  it('a time of day stays as it is, as a time column sends it too', () => {
    expect(toInput('time', '2000-01-01T15:30:00.000Z')).toBe('15:30')
    expect(toInput('time', '09:05:00')).toBe('09:05')
    expect(fromInput('time', '09:05')).toBe('09:05')
    expect(display('time', '2000-01-01T15:30:00.000Z')).toBe(new Date(2000, 0, 1, 15, 30).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' }))
  })

  it('no value is nothing, either way', () => {
    for (const kind of [ 'date', 'time', 'datetime' ]) {
      expect(toInput(kind, null)).toBe('')
      expect(fromInput(kind, '')).toBeNull()
      expect(display(kind, '')).toBe('')
    }
  })
})

describe('VsInputDatetime', () => {
  const { $util, $i18n } = createGlobals()
  const global = { config: { globalProperties: { $util, $i18n } } }
  const field = (kind, props) => mount({ extends: VsInputDatetime, kind }, { props: { label: 'When', column: 'when', options: {}, ...props }, global })

  it('uses the browser picker for its kind, with the value in it', () => {
    const at = field('datetime', { value: '2026-12-24T21:30:00.000Z' }).find('input')
    expect([ at.attributes('type'), at.element.value ]).toEqual([ 'datetime-local', '2026-12-24T15:30' ])
    expect(field('date', { value: '2026-12-24' }).find('input').attributes('type')).toBe('date')
    expect(field('time', { value: '15:30' }).find('input').attributes('type')).toBe('time')
  })

  it('passes on what is picked, and the clear button empties it', async () => {
    const w = field('datetime', { value: null })
    const input = w.find('input')
    input.element.value = '2026-12-25T09:15'
    await input.trigger('input')
    expect(w.emitted('input').at(-1)).toEqual([ '2026-12-25T15:15:00.000Z' ])
    await w.setProps({ value: '2026-12-25T15:15:00.000Z' })
    await w.find('button').trigger('click')
    expect(w.emitted('input').at(-1)).toEqual([ null ])
  })

  it('keeps what is being typed: a year typed digit by digit passes through 0002, 0020, ... and comes back from the form', async () => {
    const w = field('datetime', { value: '2026-11-30T20:29:00.000Z' })
    const input = w.find('input')
    for (const typed of [ '0002-11-30T09:15', '0020-11-30T09:15', '0202-11-30T09:15', '2026-11-30T09:15' ]) {
      input.element.value = typed
      await input.trigger('input')
      await w.setProps({ value: w.emitted('input').at(-1)[0] }) // the form passes it back
      expect(input.element.value).toBe(typed) // not put back to something else mid-typing
    }
    expect(w.emitted('input').at(-1)).toEqual([ '2026-11-30T15:15:00.000Z' ])
  })

  it('a value changed from outside (a refresh) shows in the picker', async () => {
    const w = field('date', { value: '2026-12-24' })
    await w.setProps({ value: '2027-01-02' })
    expect(w.find('input').element.value).toBe('2027-01-02')
  })

  it('a required one needs a value (and has no clear button); in a batch edit it waits for Update', async () => {
    const required = field('date', { value: null, options: { required: true } })
    expect(required.emitted('validation').at(-1)).toEqual([ false ])
    expect(required.find('button').exists()).toBe(false)
    const batch = field('date', { value: null, options: { batch: true } })
    expect(batch.find('input').attributes('disabled')).toBeDefined()
    await batch.find('select').setValue('update')
    expect(batch.find('input').attributes('disabled')).toBeUndefined()
  })

  it('read-only, it shows the value for reading', () => {
    expect(field('date', { value: '2026-12-24', options: { readonly: true } }).text()).toContain(new Date(2026, 11, 24).toLocaleDateString())
  })
})

describe('VsOutputDatetime', () => {
  it('lists a date as that day, a date-time in local time', () => {
    const out = (kind, value) => mount({ extends: VsOutputDatetime, kind }, { props: { data: { value }, options: {} } }).text()
    expect(out('date', '2026-12-24')).toBe(new Date(2026, 11, 24).toLocaleDateString())
    expect(out('datetime', '2026-12-24T21:30:00.000Z')).toBe(new Date(2026, 11, 24, 15, 30).toLocaleString())
  })
})
