// What assistive technology and the keyboard get: labels tied to their
// fields, errors read with them, groups named, the select, the dialog and
// the context menu usable from the keyboard.
import { describe, it, expect, vi } from 'vitest'
import { mount } from '@vue/test-utils'
import { reactive } from 'vue'
import { createGlobals } from '../../frontend/globals'
import VsInputString from '../../frontend/components/inputs/VsInputString.vue'
import VsInputInteger from '../../frontend/components/inputs/VsInputInteger.vue'
import VsInputCheckbox from '../../frontend/components/inputs/VsInputCheckbox.vue'
import VsInputSelect from '../../frontend/components/inputs/VsInputSelect.vue'
import VsInputArray from '../../frontend/components/inputs/VsInputArray.vue'
import VsInputRange from '../../frontend/components/inputs/VsInputRange.vue'
import VsDialog from '../../frontend/components/VsDialog.vue'
import VsContextMenu from '../../frontend/components/VsContextMenu.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const globals = createGlobals()
const global = { config: { globalProperties: { $util: globals.$util, $i18n: globals.$i18n, $dialog: globals.$dialog } } }
const field = (component, props) => mount(component, { props: { label: 'Name', column: 'name', options: {}, ...props }, global, attachTo: document.body })

describe('form fields', () => {
  it('each label points at its field; the help line describes it', () => {
    for (const component of [ VsInputString, VsInputInteger, VsInputCheckbox ]) {
      const w = field(component, { value: null, options: { description: 'Shown to everyone' } })
      const input = w.find('input:not([disabled])')
      expect(w.find('label.label').attributes('for')).toBe(input.attributes('id'))
      expect(document.getElementById(input.attributes('aria-describedby'))?.textContent).toContain('Shown to everyone')
      w.unmount()
    }
  })

  it('a field in error says so (aria-invalid), a required one too', () => {
    const w = field(VsInputString, { value: 'x', options: { error: 'has already been taken', required: true } })
    const input = w.find('input')
    expect([ input.attributes('aria-invalid'), input.attributes('aria-required') ]).toEqual([ 'true', 'true' ])
    expect(document.getElementById(input.attributes('aria-describedby')).textContent).toContain('has already been taken')
    w.unmount()
  })

  it('a batch field names its Ignore/Update select', () => {
    const w = field(VsInputString, { value: null, options: { batch: true } })
    expect(w.find('select').attributes('aria-label')).toBe('Batch: Name')
    w.unmount()
  })

  it('a range is a group named by its label, From and To named', () => {
    const w = field(VsInputRange, { label: 'Ages', options: { range_of: 'integer' }, value: null })
    const [ from, to ] = w.findAll('input[type="number"]')
    expect([ from.attributes('aria-label'), to.attributes('aria-label') ]).toEqual([ 'Ages: From', 'Ages: To' ])
    expect(w.find('label.label').attributes('for')).toBe(from.attributes('id'))
    w.unmount()
  })
})

describe('the array editor', () => {
  it('is a group of named items; its grips move an item with the arrow keys', async () => {
    const w = field(VsInputArray, { label: 'Tags', value: [ 'a', 'b', 'c' ] })
    expect(w.find('[role="group"]').attributes('aria-labelledby')).toBe(w.find('label.label').attributes('id'))
    expect(w.findAll('input').map((i) => i.attributes('aria-label'))).toEqual([ 'Tags 1', 'Tags 2', 'Tags 3' ])
    const grips = w.findAll('.vs-input-array-handle')
    expect(grips[0].attributes('tabindex')).toBe('0')
    await grips[0].trigger('keydown', { key: 'ArrowDown' })
    expect(w.emitted('input').at(-1)).toEqual([ [ 'b', 'a', 'c' ] ])
    w.unmount()
  })
})

describe('VsSelect from the keyboard', () => {
  it('opens with Enter, moves with the arrows, picks with Enter, closes with Escape', async () => {
    const w = field(VsInputSelect, { label: 'Status', value: null, options: { select: { a: 'Active', b: 'Blocked', c: 'Closed' } } })
    const box = w.find('input[role="combobox"]')
    expect(w.find('label.label').attributes('for')).toBe(box.attributes('id'))
    expect(box.attributes('aria-expanded')).toBe('false')
    await box.trigger('keydown', { key: 'Enter' })
    expect(box.attributes('aria-expanded')).toBe('true')
    await box.trigger('keydown', { key: 'ArrowDown' })
    expect(box.attributes('aria-activedescendant')).toMatch(/-1$/) // Blocked
    await box.trigger('keydown', { key: 'Enter' })
    expect(w.emitted('input').at(-1)).toEqual([ 'b' ])
    await box.trigger('keydown', { key: 'Enter' })
    await box.trigger('keydown', { key: 'Escape' })
    expect(box.attributes('aria-expanded')).toBe('false')
    expect(w.findAll('[role="option"]').map((o) => o.text())).toEqual([ 'Active', 'Blocked', 'Closed' ])
    w.unmount()
  })
})

describe('VsDialog', () => {
  it('is a modal dialog named by its title; Escape closes it; the focus goes in, and back', async () => {
    const before = document.createElement('button')
    document.body.appendChild(before)
    before.focus()
    const w = mount(VsDialog, { props: { data: { label: 'Not saved', text: 'It is still used by badges', css_class: 'is-danger' } }, global, attachTo: document.body })
    await w.vm.$nextTick()
    const dialog = w.find('[role="dialog"]')
    expect(dialog.attributes('aria-modal')).toBe('true')
    expect(document.getElementById(dialog.attributes('aria-labelledby')).textContent).toBe('Not saved')
    expect(w.find('button.delete').attributes('aria-label')).toBe('Close')
    expect(document.activeElement).toBe(w.find('button.delete').element)
    await w.find('.vs-dialog').trigger('keydown', { key: 'Escape' })
    expect(w.emitted('close')).toBeTruthy()
    w.unmount()
    expect(document.activeElement).toBe(before)
    before.remove()
  })
})

describe('VsContextMenu from the keyboard', () => {
  it('is a menu of items the arrows go through; Enter chooses one; Escape closes it', async () => {
    const chosen = vi.fn()
    const data = reactive({ visible: true, x: 10, y: 10, items: [ { header: 'Row' }, { label: 'Edit', perform: chosen }, { label: 'Delete', disabled: true }, { label: 'Copy' } ] })
    const w = mount(VsContextMenu, { props: { data, vsid: 'v' }, global, attachTo: document.body })
    await w.vm.$nextTick() // (it focuses itself once placed)
    const menu = w.find('[role="menu"]')
    const items = w.findAll('[role="menuitem"]')
    expect(items.map((i) => i.attributes('aria-disabled') || null)).toEqual([ null, 'true', null ])
    await menu.trigger('keydown', { key: 'ArrowDown' })
    expect(document.activeElement).toBe(items[0].element)
    await menu.trigger('keydown', { key: 'ArrowDown' }) // the disabled one is skipped
    expect(document.activeElement).toBe(items[2].element)
    await menu.trigger('keydown', { key: 'ArrowDown' })
    expect(document.activeElement).toBe(items[0].element)
    expect(w.emitted('close')).toBeFalsy() // the focus moved inside it: still open
    await menu.trigger('keydown', { key: 'Enter' })
    expect(chosen).toHaveBeenCalled()
    await menu.trigger('keydown', { key: 'Escape' })
    expect(w.emitted('close')).toBeTruthy()
    w.unmount()
  })
})

describe('VsSelect inside a window that scrolls', () => {
  it('opens its list on the page itself (fixed at the field, never clipped by the window); closed, back in place', async () => {
    const w = field(VsInputSelect, { label: 'Status', value: null, options: { select: { a: 'Active', b: 'Blocked' } } })
    const box = w.find('input[role="combobox"]')
    await box.trigger('keydown', { key: 'Enter' })
    const list = document.getElementById(box.attributes('aria-controls')).closest('.vs-select-floating')
    expect(list.parentElement).toBe(document.body)
    expect(list.style.position).toBe('fixed')
    expect(list.style.display).toBe('block')
    await box.trigger('keydown', { key: 'Escape' })
    expect(w.element.contains(document.getElementById(box.attributes('aria-controls')))).toBe(true)
    w.unmount()
  })
})
