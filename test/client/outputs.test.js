// List cell outputs: a value shows formatted; no value (null, or '' for a
// column the row keeps from the user) shows nothing, never "Invalid Date",
// "0.00", "NaN" or an unticked box.
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { createGlobals } from '../../frontend/globals'
import VsOutputDatetime from '../../frontend/components/outputs/VsOutputDatetime.vue'
import VsOutputDecimal from '../../frontend/components/outputs/VsOutputDecimal.vue'
import VsOutputDuration from '../../frontend/components/outputs/VsOutputDuration.vue'
import VsOutputCheckbox from '../../frontend/components/outputs/VsOutputCheckbox.vue'

const { $util } = createGlobals()
const cell = (component, value, options = {}) => mount(component, { props: { data: { value }, options }, global: { config: { globalProperties: { $util } } } })

describe('cell outputs', () => {
  it('date-times: formatted, or nothing', () => {
    const at = '2026-12-01T10:00:00Z'
    expect(cell(VsOutputDatetime, at).text()).toBe(new Date(at).toLocaleString())
    expect(cell(VsOutputDatetime, '').text()).toBe('')
    expect(cell(VsOutputDatetime, null).text()).toBe('')
  })

  it('decimals: with their precision, or nothing', () => {
    expect(cell(VsOutputDecimal, 2.5, { precision: 2 }).text()).toBe('2.50')
    expect(cell(VsOutputDecimal, '', { precision: 2 }).text()).toBe('')
    expect(cell(VsOutputDecimal, null, { precision: 2 }).text()).toBe('')
  })

  it('durations: nothing without a value', () => {
    expect(cell(VsOutputDuration, '').text()).toBe('')
    expect(cell(VsOutputDuration, null).text()).toBe('')
  })

  it('checkboxes: ticked or not, and no box for a blanked column', () => {
    expect(cell(VsOutputCheckbox, true).find('input').element.checked).toBe(true)
    expect(cell(VsOutputCheckbox, false).find('input').element.checked).toBe(false)
    expect(cell(VsOutputCheckbox, '').find('input').exists()).toBe(false)
  })
})
