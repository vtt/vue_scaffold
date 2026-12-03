// The JSON editor (form_ui :json): pretty-printed, checked as typed,
// tidied on leaving the field; the list cell shows it compact.
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { createGlobals } from '../../frontend/globals'
import VsInputJson, { jsonText } from '../../frontend/components/inputs/VsInputJson.vue'
import VsOutputJson from '../../frontend/components/outputs/VsOutputJson.vue'

const { $util, $i18n } = createGlobals()
const global = { config: { globalProperties: { $util, $i18n } } }
const field = (props) => mount(VsInputJson, { props: { label: 'Settings', column: 'settings', options: {}, ...props }, global })

describe('VsInputJson', () => {
  it('shows the value as pretty JSON, its label tied to the field', () => {
    const w = field({ value: { volume: 7 } })
    expect(w.find('textarea').element.value).toBe('{\n  "volume": 7\n}')
    expect(w.find('label').attributes('for')).toBe(w.find('textarea').attributes('id'))
    expect(jsonText(null)).toBe('')
  })

  it('checks it as typed, sends the text, and tidies valid JSON on leaving', async () => {
    const w = field({ value: null })
    const area = w.find('textarea')
    area.element.value = '{"a": '
    await area.trigger('input')
    expect(w.text()).toContain('Not valid JSON')
    expect(w.emitted('validation').at(-1)).toEqual([ false ])
    expect(area.attributes('aria-invalid')).toBe('true')
    area.element.value = '{"a":1}'
    await area.trigger('input')
    expect(w.emitted('input').at(-1)).toEqual([ '{"a":1}' ])
    await area.trigger('blur')
    expect(w.emitted('input').at(-1)).toEqual([ '{\n  "a": 1\n}' ])
  })

  it('the list cell is compact', () => {
    expect(mount(VsOutputJson, { props: { data: { value: { a: 1, b: [ 2 ] } }, options: {} }, global }).text()).toBe('{"a":1,"b":[2]}')
  })
})
