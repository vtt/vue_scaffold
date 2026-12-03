// Searching a file column (VsScaffold): has a file or none, its name (text),
// its type (a select of kinds), its size (a number and a unit); another
// operator starts the values over; the search summary shows the unit.
import { describe, it, expect, vi } from 'vitest'
import { reactive } from 'vue'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const m = VsScaffold.methods

function scaffold(applied = {}) {
  const vm = reactive({
    scaffold: { config: { columns: { image: { label: 'Image', search_ui: 'file', options: {} } }, search: { columns: [ 'image' ], optional_columns: [] } }, searching: { columns: applied } },
    searching: { columns: {}, operators: {} },
    $i18n: { translate: (scope, key, fallback) => fallback }
  })
  for (const name of [ 'search_kind', 'search_choices', 'search_operators', 'search_unit', 'search_operator_changed', 'search_reset' ]) vm[name] = (...a) => m[name].call(vm, ...a)
  vm.search_reset(false)
  return vm
}

describe('VsScaffold file search', () => {
  it('offers having a file, its name, type and size', () => {
    const vm = scaffold()
    expect(vm.searching.operators.image.map((o) => o.value)).toEqual([
      'is_not_null', 'is_null', 'file_name_contains', 'file_name_equals', 'file_type_is', 'file_type_is_not', 'file_size_gt', 'file_size_lt', 'file_size_between'
    ])
    expect(vm.searching.columns.image).toEqual({ operator: 'is_not_null', value1: '', value2: '', unit: 'MB' })
  })

  it('gives each operator its input', () => {
    const vm = scaffold()
    const kind = (operator) => { vm.searching.columns.image.operator = operator; return [ vm.search_kind('image'), vm.search_unit('image') ] }
    expect(kind('is_null')).toEqual([ 'none', false ])
    expect(kind('file_name_contains')).toEqual([ 'text', false ])
    expect(kind('file_type_is')).toEqual([ 'select', false ])
    expect(kind('file_size_between')).toEqual([ 'number', true ])
    expect(vm.search_choices('image').map((c) => c[0])).toContain('pdf')
    expect(vm.search_choices('image').find((c) => c[0] == 'spreadsheet')[1]).toBe('Spreadsheet (Excel, CSV, ...)')
  })

  it('starts the values over for another operator', () => {
    const vm = scaffold()
    Object.assign(vm.searching.columns.image, { operator: 'file_type_is', value1: 'pdf' })
    vm.searching.columns.image.operator = 'file_name_contains'
    vm.search_operator_changed('image')
    expect(vm.searching.columns.image.value1).toBe('')
  })

  it('sums up a search made by the kind of file and the size with its unit', () => {
    const summary = (condition) => {
      const vm = scaffold({ image: condition })
      vm.scaffold.searching.columns = { image: condition }
      return VsScaffold.computed.search_params.call(vm)[0]
    }
    expect(summary({ operator: 'file_type_is', value1: 'pdf', value2: '' })).toMatchObject({ operator: 'type is', value1: 'PDF', value2: null })
    expect(summary({ operator: 'file_size_between', value1: '1', value2: '5', unit: 'KB' })).toMatchObject({ operator: 'size between', value1: '1 KB', value2: '5 KB' })
  })
})

describe('VsScaffold picture columns (options.image)', () => {
  const columns = {
    picture: { label: 'Picture', ui: 'file', options: { image: { width: 40, height: 40 } } },
    contract: { label: 'Contract', ui: 'file', options: {} },
    name: { label: 'Name', ui: 'string', options: { image: true } } // (not a file: no picture)
  }
  const vm = { scaffold: { config: { columns } } }

  it('are as wide as their pictures; the other columns share the rest', () => {
    expect(VsScaffold.computed.image_columns.call(vm)).toEqual([ 'picture' ])
    expect([ m.image_width.call(vm, 'picture'), m.image_width.call(vm, 'contract') ]).toEqual([ 40, null ])
  })
})
