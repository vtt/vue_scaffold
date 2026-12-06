// Form inputs: validation (the field turns red, the form hears 'validation'),
// the password field (a native one), and the duration field.
import { describe, it, expect, vi, afterEach } from 'vitest'
import { mount } from '@vue/test-utils'
import { nextTick } from 'vue'
import { createGlobals } from '../../frontend/globals'
import VsInputString from '../../frontend/components/inputs/VsInputString.vue'
import VsInputDecimal from '../../frontend/components/inputs/VsInputDecimal.vue'
import VsInputInteger from '../../frontend/components/inputs/VsInputInteger.vue'
import VsInputPassword from '../../frontend/components/inputs/VsInputPassword.vue'
import VsDuration from '../../frontend/components/VsDuration.vue'

const { $util, $i18n } = createGlobals()
const global = { config: { globalProperties: { $util, $i18n } } }
const field = (component, props) => mount(component, { props: { label: 'Field', column: 'field', ...props }, global })
const valid = (wrapper) => wrapper.emitted('validation').at(-1)[0]
const css = (wrapper) => wrapper.find('input').classes()

describe('VsInputString', () => {
  it('checks an email, and a required value', async () => {
    const email = field(VsInputString, { value: 'jane@example.org', options: { email: true } })
    expect(valid(email)).toBe(true)
    expect(css(email)).toContain('is-success')
    await email.setProps({ value: 'jane@' })
    expect(valid(email)).toBe(false)
    expect(css(email)).toContain('is-danger')

    const required = field(VsInputString, { value: null, options: { required: true } })
    expect(valid(required)).toBe(false)
  })

  it('passes what is typed on, and Enter', async () => {
    const wrapper = field(VsInputString, { value: '', options: {} })
    const input = wrapper.find('input')
    input.element.value = 'Big'
    await input.trigger('input')
    await input.trigger('keyup.enter')
    expect(wrapper.emitted('input')).toEqual([ [ 'Big' ] ])
    expect(wrapper.emitted('enter')).toHaveLength(1)
  })

  it('in a batch edit, a field left on "Ignore" is valid and disabled', async () => {
    const wrapper = field(VsInputString, { value: null, options: { required: true, batch: true } })
    expect(valid(wrapper)).toBe(true)
    expect(wrapper.find('input').attributes('disabled')).toBeDefined()
    await wrapper.find('select').setValue('update')
    expect(wrapper.emitted('batching')).toEqual([ [ 'update' ] ])
    expect(valid(wrapper)).toBe(false) // now it is changed, so it must be filled in
  })
})

describe('VsInputDecimal', () => {
  it('checks the minimum and maximum', async () => {
    const wrapper = field(VsInputDecimal, { value: 5, options: { minimum: 1, maximum: 10 } })
    expect(valid(wrapper)).toBe(true)
    await wrapper.setProps({ value: '10.5' })
    expect(valid(wrapper)).toBe(false)
    await wrapper.setProps({ value: 0.5 })
    expect(valid(wrapper)).toBe(false)
  })

  it('a limit of 0 counts', async () => {
    const wrapper = field(VsInputDecimal, { value: -0.5, options: { minimum: 0 } })
    expect(valid(wrapper)).toBe(false)
    await wrapper.setProps({ value: 0 })
    expect(valid(wrapper)).toBe(true)
  })

  it('uses a validation function when the column gives one', () => {
    const even = field(VsInputDecimal, { value: 3, options: { validation: (v) => v % 2 === 0 } })
    expect(valid(even)).toBe(false)
  })
})

describe('VsInputInteger', () => {
  it('checks the minimum and maximum, a limit of 0 included', async () => {
    const wrapper = field(VsInputInteger, { value: 5, options: { minimum: 1, maximum: 10 } })
    expect(valid(wrapper)).toBe(true)
    await wrapper.setProps({ value: 0 })
    expect(valid(wrapper)).toBe(false)
    await wrapper.setProps({ value: '11' })
    expect(valid(wrapper)).toBe(false)

    const zero = field(VsInputInteger, { value: -1, options: { minimum: 0 } })
    expect(valid(zero)).toBe(false)
  })

  it('leaves an empty field to the required check', () => {
    expect(valid(field(VsInputInteger, { value: '', options: { minimum: 1 } }))).toBe(true)
  })
})

describe('VsInputPassword', () => {
  afterEach(() => vi.useRealTimers())

  // types into the field as a browser would: the field's text with the
  // caret after the change
  async function type(wrapper, text, caret = text.length) {
    const input = wrapper.find('input')
    input.element.value = text
    input.element.selectionStart = input.element.selectionEnd = caret
    await input.trigger('input')
  }

  it('is a real password field: the browser masks it, password managers fill it, the value passes on', async () => {
    const wrapper = field(VsInputPassword, { value: '', options: {} })
    const input = wrapper.find('input')
    expect(input.attributes('type')).toBe('password')
    expect(input.attributes('autocomplete')).toBe('current-password')
    await type(wrapper, 'secret-123')
    expect(wrapper.emitted('input').at(-1)).toEqual([ 'secret-123' ])
    expect(field(VsInputPassword, { column: 'password', value: '', options: {} }).find('input').attributes('autocomplete')).toBe('new-password')
    expect(field(VsInputPassword, { value: '', options: { autocomplete: 'off' } }).find('input').attributes('autocomplete')).toBe('off')
  })

  it('checks the minimum length, and that the confirmation matches its password', async () => {
    const short = field(VsInputPassword, { value: 'abc', options: { minlength: 8 } })
    expect(valid(short)).toBe(false)

    const container = { components: [ { column: 'password', value: 'secret-123' } ] }
    const confirmation = field(VsInputPassword, { column: 'password_confirmation', value: 'secret-12', container, options: { match: 'password' } })
    expect(valid(confirmation)).toBe(false)
    await confirmation.setProps({ value: 'secret-123' })
    expect(valid(confirmation)).toBe(true)

    // both untouched (null) or both cleared (''): equal
    const empty = field(VsInputPassword, { value: '', container: { components: [ { column: 'password', value: null } ] }, options: { match: 'password' } })
    expect(valid(empty)).toBe(true)
  })
})

describe('VsDuration', () => {
  const boxes = (wrapper) => wrapper.findAll('input').map((i) => i.element.value)

  it('splits a value into hours, minutes and seconds', () => {
    const wrapper = mount(VsDuration, { props: { modelValue: '12:05:09' } })
    expect(boxes(wrapper)).toEqual([ '12', '5', '9' ])
  })

  it('keeps each part in range, ignores letters, and passes on h:m:s', async () => {
    const wrapper = mount(VsDuration, { props: { modelValue: '' } })
    const [ hours, minutes ] = wrapper.findAll('input')
    minutes.element.value = '75'
    await minutes.trigger('input', { data: '5' })
    expect(wrapper.emitted('update:modelValue').at(-1)).toEqual([ '0:59:0' ])

    hours.element.value = '2x'
    await hours.trigger('input', { data: 'x' })
    expect(hours.element.value).toBe('0') // the letter is taken back
  })

  it('shows a value changed from outside (the search form\'s Reset)', async () => {
    const wrapper = mount(VsDuration, { props: { modelValue: '1:30:0' } })
    await wrapper.setProps({ modelValue: '' })
    expect(boxes(wrapper)).toEqual([ '0', '0', '0' ])
    await wrapper.setProps({ modelValue: '2:5:7' })
    expect(boxes(wrapper)).toEqual([ '2', '5', '7' ])
  })

  it('spins up and down within range', async () => {
    const wrapper = mount(VsDuration, { props: { modelValue: '0:59:0' } })
    const [ hourUp, hourDown, minuteUp ] = wrapper.findAll('button')
    await minuteUp.trigger('click')
    await hourDown.trigger('click')
    await hourUp.trigger('click')
    await nextTick()
    expect(wrapper.emitted('update:modelValue').map(([ v ]) => v)).toEqual([ '0:59:0', '0:59:0', '1:59:0' ])
  })
})
