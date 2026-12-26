// Pop-out windows (VsWindow): opening at the content's size, following the
// content's height up to the area's, keeping a size set by hand, and filling
// the area on a narrow screen. jsdom lays nothing out, so the tests set
// the sizes the browser would measure.
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import { reactive, nextTick } from 'vue'
import VsWindow from '../../frontend/components/VsWindow.vue'

// sizes read through getters, so a test changes them as content would
function sized(el, sizes) {
  for (const prop of [ 'offsetWidth', 'offsetHeight', 'clientWidth', 'clientHeight' ]) {
    Object.defineProperty(el, prop, { configurable: true, get: () => (typeof sizes[prop] === 'function' ? sizes[prop]() : sizes[prop] || 0) })
  }
}

const AREA = { width: 1600, height: 900 } // between the navbar and the status bar
const CHROME = 30                          // title bar and borders

function setup({ screen = 1920 } = {}) {
  document.body.innerHTML = '<div id="row"></div><div id="vs-windows"></div><div id="vs-taskbar"></div>'
  sized(document.getElementById('vs-windows'), { clientWidth: AREA.width, clientHeight: AREA.height })
  const shared = reactive({ screen: { width: screen, height: 1000 }, settings: {} })
  const content = { height: 300, width: 500 }
  const wrapper = mount(VsWindow, {
    props: { to: '#row', popped: false, context: 'Big project' },
    slots: { default: '<div class="list">rows</div>' },
    attachTo: document.body,
    global: {
      config: { globalProperties: { $util: { shared }, $i18n: { translate: (c, k, fallback) => fallback } } }
    }
  })
  const vm = wrapper.vm
  // the box measures its content plus the title bar; the body holds the content
  sized(vm.$refs.box, { offsetWidth: () => content.width, offsetHeight: () => (vm.height ?? content.height + CHROME) })
  sized(vm.$refs.body, { clientHeight: () => (vm.height ?? content.height + CHROME) - CHROME })
  sized(vm.$refs.body.firstElementChild, { offsetHeight: () => content.height })
  return { wrapper, vm, content, shared }
}

async function popOut(wrapper) {
  await wrapper.setProps({ popped: true })
  await flushPromises(); await nextTick(); await nextTick(); await nextTick()
}

const contentObserver = (vm) => vm.content_observer

describe('VsWindow', () => {
  beforeEach(() => { ResizeObserver.instances.length = 0 })
  afterEach(() => { document.body.innerHTML = '' })

  it('takes the keyboard when popped out, gives it back when docked', async () => {
    const { wrapper, vm } = setup()
    const opener = document.createElement('button')
    document.body.appendChild(opener)
    opener.focus()
    await popOut(wrapper)
    expect(document.activeElement).toBe(vm.$refs.body) // Page Up/Down scroll the window, not the list behind
    expect(vm.$refs.body.getAttribute('tabindex')).toBe('-1')
    await wrapper.setProps({ popped: false })
    await nextTick()
    expect(document.activeElement).toBe(opener)
    expect(vm.$refs.body.hasAttribute('tabindex')).toBe(false)
    wrapper.unmount()
  })

  it('leaves the focus on a field the content focused itself', async () => {
    const { wrapper, vm } = setup()
    await wrapper.setProps({ popped: true })
    const field = document.createElement('input')
    vm.$refs.body.appendChild(field)
    field.focus()
    await flushPromises(); await nextTick(); await nextTick()
    expect(document.activeElement).toBe(field)
    wrapper.unmount()
  })

  it('pops out on any screen', async () => {
    for (const screen of [ 1920, 390 ]) {
      const { wrapper, vm } = setup({ screen })
      vm.win.popout()
      expect(wrapper.emitted('popout')).toHaveLength(1)
      wrapper.unmount()
    }
  })

  it("shows the list's menu (⋮) at the left of its title bar", async () => {
    const { wrapper, vm } = setup({ screen: 390 })
    const menu = vi.fn()
    vm.win.menu = menu
    await popOut(wrapper)
    const buttons = Array.from(document.querySelectorAll('#vs-windows .vs-window-bar > *'))
    expect(buttons[0].classList).toContain('vs-window-menu')
    expect(buttons[1].classList).toContain('vs-window-title')
    buttons[0].click()
    expect(menu).toHaveBeenCalledOnce()
    wrapper.unmount()
  })

  it('on a narrow screen (a phone) fills the area, with nothing to drag or resize', async () => {
    const { wrapper, vm } = setup({ screen: 390 })
    await popOut(wrapper)
    expect([ vm.x, vm.y, vm.width, vm.height ]).toEqual([ 0, 0, AREA.width, AREA.height ])
    const box = document.querySelector('#vs-windows .vs-window')
    expect(box.classList).toContain('vs-window-full')
    expect(document.querySelector('#vs-windows .vs-window-resize')).toBeNull()
    vm.drag_start({ button: 0, preventDefault: () => {}, clientX: 5, clientY: 5 })
    expect(vm.moving).toBeNull()
    wrapper.unmount()
  })

  it('opens at its content size (at least 640 wide), in the middle of the area, titled with its record', async () => {
    const { wrapper, vm } = setup()
    vm.win.title = 'Tasks'
    await popOut(wrapper)
    expect(vm.width).toBe(640)
    expect(vm.height).toBe(300 + CHROME)
    expect(vm.x).toBe((AREA.width - 640) / 2)
    expect(vm.y).toBe(Math.round((AREA.height - 330) / 2))
    expect(document.querySelector('#vs-windows .vs-window-title').textContent).toBe('Tasks — Big project')
  })

  it('follows its content: grows with new rows, up to the area height, and shrinks again', async () => {
    const { wrapper, vm, content } = setup()
    await popOut(wrapper)

    content.height = 500
    contentObserver(vm).trigger()
    expect(vm.height).toBe(500 + CHROME)

    content.height = 2000 // more rows than fit
    contentObserver(vm).trigger()
    expect(vm.height).toBe(AREA.height)
    expect(vm.y).toBe(0) // moved up rather than running past the bottom

    content.height = 100
    contentObserver(vm).trigger()
    expect(vm.height).toBe(200) // never below the minimum height
  })

  it("counts its content's margins and the body's padding", async () => {
    const { wrapper, vm, content } = setup()
    await popOut(wrapper)
    vm.$refs.body.style.paddingTop = '8px'
    vm.$refs.body.style.paddingBottom = '8px'
    vm.$refs.body.firstElementChild.style.marginBottom = '12px'
    content.height = 500
    contentObserver(vm).trigger()
    expect(vm.height).toBe(500 + 12 + 16 + CHROME)
  })

  it('settles at the taller height when the content goes back and forth with it (a scrollbar that comes and goes), never shaking', async () => {
    const { wrapper, vm } = setup()
    await popOut(wrapper)
    // short of room, a scrollbar: the text narrower, taller; room enough, none: shorter again
    sized(vm.$refs.body.firstElementChild, { offsetHeight: () => (vm.height >= 360 ? 300 : 330) })
    const heights = []
    for (let i = 0; i < 10; i++) { contentObserver(vm).trigger(); heights.push(vm.height) }
    expect(heights.slice(-4)).toEqual([ 360, 360, 360, 360 ])
  })

  it('keeps a height set by hand when the content changes', async () => {
    const { wrapper, vm, content } = setup()
    await popOut(wrapper)
    vm.resize_start({ button: 0, clientX: 0, clientY: 0, preventDefault() {} })
    vm.drag_move({ clientX: 100, clientY: 120 })
    vm.drag_end()
    expect(vm.height).toBe(330 + 120)
    expect(vm.width).toBe(640 + 100)

    content.height = 800
    contentObserver(vm).trigger()
    expect(vm.height).toBe(450)
  })

  it('stays inside the area when moved', async () => {
    const { wrapper, vm } = setup()
    await popOut(wrapper)
    vm.drag_start({ button: 0, clientX: 0, clientY: 0, preventDefault() {} })
    vm.drag_move({ clientX: 5000, clientY: -5000 })
    vm.drag_end()
    expect(vm.x).toBe(AREA.width - vm.width)
    expect(vm.y).toBe(0)
  })

  it('minimizes to the taskbar and comes back', async () => {
    const { wrapper, vm } = setup()
    vm.win.title = 'Tasks'
    await popOut(wrapper)
    document.querySelector('#vs-windows .vs-window-button').click() // the first button: minimize (teleported out of the wrapper)
    await nextTick()
    expect(vm.win.minimized).toBe(true)
    const item = document.querySelector('#vs-taskbar .vs-taskbar-item')
    expect(item.textContent).toContain('Tasks — Big project')
    item.click()
    await nextTick()
    expect(vm.win.minimized).toBe(false)
  })

  it('fills the area when the screen gets narrow, and is a window of its own size again when wide', async () => {
    const { wrapper, vm, shared } = setup()
    await popOut(wrapper)
    shared.screen.width = 900
    await nextTick()
    expect(wrapper.emitted('restore')).toBeUndefined()
    expect(vm.win.desktop).toBe(false)
    expect([ vm.x, vm.y, vm.width, vm.height ]).toEqual([ 0, 0, AREA.width, AREA.height ])
    shared.screen.width = 1920
    await nextTick(); await nextTick(); await nextTick()
    expect(vm.width).toBe(640)
    wrapper.unmount()
  })
})
