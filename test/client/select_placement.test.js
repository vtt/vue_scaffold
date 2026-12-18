// A select's list, open: on the page itself (fixed), under the field, or over
// it when there's more room above than it needs below. Over it, its top is
// auto (never Bulma's dropdown-menu top: 100%, which pushed the list off the
// bottom of the window: only its first item, if any, showed).
import { it, expect, vi } from 'vitest'
import { mount } from '@vue/test-utils'
import VsSelect from '../../frontend/components/VsSelect.vue'

const globals = { $i18n: { translate: (_c, _k, f) => f }, $util: { debounce: (fn) => fn }, $axios: vi.fn() }

function opened(fieldTop) {
  const w = mount(VsSelect, { props: { options: { select: { a: 'A', b: 'B', c: 'C' } }, value: 'a' }, global: { config: { globalProperties: globals } } })
  vi.spyOn(w.vm.$refs.select, 'getBoundingClientRect').mockReturnValue({ top: fieldTop, bottom: fieldTop + 30, left: 10, width: 200 })
  w.vm.position()
  return w.vm.menu_style
}

it('under the field: its top set, its bottom auto', () => {
  const style = opened(100)
  expect([ style.top, style.bottom ]).toEqual([ '130px', 'auto' ])
})

it('over the field (little room below): its bottom set, its top auto', () => {
  const style = opened(window.innerHeight - 60)
  expect(style.top).toBe('auto')
  expect(style.bottom).toBe(`${60}px`)
})
