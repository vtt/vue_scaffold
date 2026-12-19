// The status line (VsStatus): its history button. a[disabled] takes no clicks
// whatever its value (the stylesheet's pointer-events: none), so the button
// carries no disabled attribute at all once there's history to show.
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { reactive, nextTick } from 'vue'
import VsStatus from '../../frontend/components/VsStatus.vue'

function status() {
  return reactive({
    set(success, message) { if (this.message) this.history.push({ success: this.success, message: this.message, timestamp: this.timestamp, latency: 1 }); this.success = success; this.message = message; this.timestamp = new Date() },
    history: [], message: null, success: null, timestamp: null, latency: null
  })
}

describe('VsStatus', () => {
  it('the history button: disabled without history; with it, no disabled attribute, and a click shows the history', async () => {
    const s = status()
    s.set(true, 'First')
    const wrapper = mount(VsStatus, { props: { status: s } })
    const button = wrapper.find('.vs-status > a')
    expect(button.attributes('disabled')).toBeDefined()
    s.set(true, 'Second')
    s.set(false, 'Third')
    await nextTick()
    expect(button.attributes('disabled')).toBeUndefined() // (not "false": that would still match a[disabled])
    expect(wrapper.find('.vs-status-history').element.style.display).toBe('none')
    await button.trigger('click')
    expect(wrapper.find('.vs-status-history').element.style.display).toBe('block')
    expect(wrapper.findAll('.vs-status-history tr').map((tr) => tr.find('.vs-status-message').text())).toEqual([ 'First', 'Second' ])
    await button.trigger('click')
    expect(wrapper.find('.vs-status-history').element.style.display).toBe('none')
  })
})
