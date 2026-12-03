// Inputs by column type: durations (seconds) in hours, minutes and seconds;
// values with a format of their own checked as typed; web addresses and
// phone numbers as links, colors with a swatch.
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { createGlobals } from '../../frontend/globals'
import { fits, formatOf } from '../../frontend/formats'
import { fromSeconds, toSeconds, formatDuration } from '../../frontend/durations'
import VsInputDuration from '../../frontend/components/inputs/VsInputDuration.vue'
import VsInputString from '../../frontend/components/inputs/VsInputString.vue'
import VsOutputString from '../../frontend/components/outputs/VsOutputString.vue'
import VsOutputDuration from '../../frontend/components/outputs/VsOutputDuration.vue'

const { $util, $i18n } = createGlobals()
const global = { config: { globalProperties: { $util, $i18n } } }
const cell = (component, value, options = {}) => mount(component, { props: { data: { value }, options }, global })

describe('formats.js', () => {
  it('knows each format, from the database type or vs_config', () => {
    expect([ formatOf({ format: 'inet' }), formatOf({ url: true }), formatOf({ tel: true }), formatOf({ color: true }), formatOf({}) ]).toEqual([ 'inet', 'url', 'tel', 'color', null ])
  })

  it('checks values, and no value is nothing to check', () => {
    const ok = { inet: [ '192.168.1.5', '10.0.0.0/8', '2001:db8::1' ], cidr: [ '10.0.0.0/8' ], macaddr: [ '08:00:2b:01:02:03', '08002b010203' ],
                 uuid: [ '0195f3a2-6b1c-7d4e-8f90-123456789abc' ], url: [ 'https://example.org/page' ], color: [ '#1a2b3c' ], tel: [ '+1 (555) 010-2000' ] }
    const bad = { inet: [ '192.168.1.500', '1.2.3', '10.0.0.0/33' ], macaddr: [ '08:00:2b' ], uuid: [ 'not-a-uuid' ], url: [ 'example.org', 'ftp://x.org' ], color: [ 'red', '#123' ], tel: [ 'call me' ] }
    const options = (f) => [ 'url', 'color', 'tel' ].includes(f) ? { [f]: true } : { format: f }
    for (const [ f, values ] of Object.entries(ok)) for (const v of values) expect(fits(options(f), v), `${f} ${v}`).toBe(true)
    for (const [ f, values ] of Object.entries(bad)) for (const v of values) expect(fits(options(f), v), `${f} ${v}`).toBe(false)
    expect(fits({ format: 'bit', bit_length: 4 }, '1010')).toBe(true)
    expect(fits({ format: 'bit', bit_length: 4 }, '101')).toBe(false)
    expect(fits({ format: 'bit_varying', bit_length: 8 }, '101')).toBe(true)
    expect(fits({ format: 'bit_varying', bit_length: 2 }, '101')).toBe(false)
    expect(fits({ format: 'bit_varying' }, '102')).toBe(false)
    expect(fits({ format: 'inet' }, '')).toBe(true)
    expect(fits({ format: 'inet' }, null)).toBe(true)
  })
})

describe('durations.js', () => {
  it('seconds to h:m:s and back, and for reading', () => {
    expect(fromSeconds(5400)).toBe('1:30:0')
    expect(toSeconds('1:30:0')).toBe(5400)
    expect(toSeconds('')).toBeNull()
    expect(formatDuration(3725)).toBe('1:02:05')
    expect(formatDuration(null)).toBe('')
  })
})

describe('VsInputDuration', () => {
  const field = (props) => mount(VsInputDuration, { props: { label: 'Spent', column: 'spent', options: {}, ...props }, global })

  it('shows the seconds in hours, minutes and seconds, and sends seconds back', async () => {
    const w = field({ value: 3725 })
    const inputs = w.findAll('.vs-duration input')
    expect(inputs.map((i) => i.element.value)).toEqual([ '1', '2', '5' ])
    inputs[0].element.value = '2'
    await inputs[0].trigger('input')
    expect(w.emitted('input').at(-1)).toEqual([ 7325 ])
  })

  it('read-only shows it formatted; disabled disables the fields', () => {
    expect(field({ value: 3725, options: { readonly: true } }).text()).toContain('1:02:05')
    expect(field({ value: 60, options: { disabled: true } }).findAll('.vs-duration input').every((i) => i.element.disabled)).toBe(true)
  })
})

describe('VsInputString with a format', () => {
  const field = (options, value) => mount(VsInputString, { props: { label: 'X', column: 'x', options, value }, global })

  it('uses the browser input for url, tel and color, and shows a value that does not fit', () => {
    expect(field({ url: true }, '').find('input').attributes('type')).toBe('url')
    expect(field({ tel: true }, '').find('input').attributes('type')).toBe('tel')
    expect(field({ format: 'inet' }, '192.168.1.500').emitted('validation').at(-1)).toEqual([ false ])
    expect(field({ format: 'inet' }, '192.168.1.5').emitted('validation').at(-1)).toEqual([ true ])
  })
})

describe('outputs', () => {
  it('a web address and a phone number are links, a color has a swatch, only when they fit', () => {
    const a = cell(VsOutputString, 'https://example.org', { url: true }).find('a')
    expect([ a.attributes('href'), a.attributes('target'), a.attributes('rel') ]).toEqual([ 'https://example.org', '_blank', 'noopener noreferrer' ])
    expect(cell(VsOutputString, '+1 (555) 010-2000', { tel: true }).find('a').attributes('href')).toBe('tel:+15550102000')
    expect(cell(VsOutputString, 'javascript:alert(1)', { url: true }).find('a').exists()).toBe(false)
    expect(cell(VsOutputString, '#1a2b3c', { color: true }).find('.vs-output-swatch').exists()).toBe(true)
    expect(cell(VsOutputString, 'red', { color: true }).find('.vs-output-swatch').exists()).toBe(false)
  })

  it('a duration in seconds reads as h:mm:ss', () => {
    expect(cell(VsOutputDuration, 3725).text()).toBe('1:02:05')
  })
})
