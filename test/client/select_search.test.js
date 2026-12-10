// A select of more records than it was sent (options.remote): its search
// box asks the server (VsInputSelect: the form's refresh of that field
// alone, its text as the field's search), shows the matches as they came
// (found by more than their labels) and how many more there are; an older
// search's late answer is dropped.
import { describe, it, expect, vi } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import { reactive } from 'vue'
import VsSelect from '../../frontend/components/VsSelect.vue'
import VsInputSelect from '../../frontend/components/inputs/VsInputSelect.vue'

const globals = { $i18n: { translate: (_c, _k, fallback) => fallback }, $util: { debounce: (fn) => fn }, $axios: vi.fn() }

describe('VsSelect remote', () => {
  it('asks for the search instead of filtering, shows what came and how many more', async () => {
    const options = reactive({ remote: true, more: 120, select: [ [ 'a', 'Apollo' ], [ 'b', 'Beta' ] ] })
    const wrapper = mount(VsSelect, { props: { options, value: null }, global: { config: { globalProperties: globals } } })
    expect(wrapper.vm.show_search).toBe(true)
    wrapper.vm.search = 'zz'
    wrapper.vm.do_search()
    expect(wrapper.emitted('search')).toEqual([ [ 'zz' ] ])
    expect(wrapper.vm.items.map((i) => i.label)).toEqual([ 'Apollo', 'Beta' ])  // (not filtered by label here)
    options.select = [ [ 'z', 'Zeta (found by its email)' ] ]
    options.more = 0
    await flushPromises()
    expect(wrapper.vm.items.map((i) => i.label)).toEqual([ 'Zeta (found by its email)' ])
    options.more = 7
    options.page_size = 100
    await flushPromises()
    expect(wrapper.vm.more_text).toBe('Show 7 more (7 left)')
    wrapper.find('.vs-select-more').trigger('mousedown')
    expect(wrapper.emitted('more')).toEqual([ [ 'zz' ] ])                       // (the next page of what's searched)
    options.more = true
    expect(wrapper.vm.more_text).toBe('Show 100 more')                          // (how many left: unknown)
    options.more = 0
    await flushPromises()
    expect(wrapper.find('.vs-select-more').exists()).toBe(false)
  })
})

describe('VsInputSelect remote_search', () => {
  function field(answers) {
    const project = { column: 'project', ui: 'select', value: 'p1', options: { column: 'project_id', remote: true, select: [] } }
    const name = { column: 'name', ui: 'string', value: 'Launch', options: {} }
    const container = reactive({ path: '/en/tasks/new', refresh_params: { _nesting_: { association: 'tasks' } }, components: [ name, project ] })
    const vm = { container, column: 'project', options: container.components[1].options, $axios: vi.fn(() => answers.shift()) }
    vm.remote_page = VsInputSelect.methods.remote_page.bind(vm)
    return { vm, options: container.components[1].options }
  }
  const answer = (select, more) => Promise.resolve({ data: { _panel_: { components: [ { column: 'project', options: { select, more } } ] } } })

  it("sends the form's values, the search on its own field, that field alone; takes the matches", async () => {
    const { vm, options } = field([ answer([ [ 'z', 'Zeta' ] ], 0) ])
    VsInputSelect.methods.remote_search.call(vm, 'ze')
    const params = vm.$axios.mock.calls[0][0].params
    expect(params._refresh_).toEqual({ name: { value: 'Launch' }, project_id: { value: 'p1', search: 'ze', offset: 0 } })
    expect(JSON.parse(params._only_)).toEqual([ 'project' ])
    expect(params._nesting_).toEqual({ association: 'tasks' })
    expect(options.searching).toBe(true)
    await flushPromises()
    expect(options).toMatchObject({ select: [ [ 'z', 'Zeta' ] ], more: 0, searching: false })
  })

  it('Show more: asks from where the last page ended, adds the page below, none twice', async () => {
    const { vm, options } = field([ answer([ [ 'p1', 'Apollo' ], [ 'c', 'Ceres' ] ], 1) ])
    Object.assign(options, { select: [ [ 'p1', 'Apollo' ], [ 'b', 'Beta' ] ], next_offset: 2, more: 2 })
    VsInputSelect.methods.remote_more.call(vm, 'a')
    expect(vm.$axios.mock.calls[0][0].params._refresh_.project_id).toEqual({ value: 'p1', search: 'a', offset: 2 })
    await flushPromises()
    expect(options.select).toEqual([ [ 'p1', 'Apollo' ], [ 'b', 'Beta' ], [ 'c', 'Ceres' ] ])
    expect(options.more).toBe(1)
  })

  it("drops an older search's late answer", async () => {
    let late
    const { vm, options } = field([ new Promise((resolve) => { late = resolve }), answer([ [ 'n', 'New' ] ], 0) ])
    VsInputSelect.methods.remote_search.call(vm, 'o')
    VsInputSelect.methods.remote_search.call(vm, 'ne')
    await flushPromises()
    late({ data: { _panel_: { components: [ { column: 'project', options: { select: [ [ 'o', 'Old' ] ], more: 3 } } ] } } })
    await flushPromises()
    expect(options.select).toEqual([ [ 'n', 'New' ] ])
  })
})
