// What jsdom lacks and the client uses: Web Audio ($audio), ResizeObserver
// (pop-out windows), scrollIntoView. Tests that need them drive them directly.
class FakeAudioContext {
  constructor() { this.currentTime = 0; this.destination = {} }
  createOscillator() { return { connect() {}, start() {}, stop() {}, frequency: {} } }
  createGain() { return { connect() {}, gain: { setValueAtTime() {}, exponentialRampToValueAtTime() {} } } }
}
window.AudioContext = FakeAudioContext

class FakeResizeObserver {
  static instances = []
  constructor(callback) { this.callback = callback; this.observed = []; FakeResizeObserver.instances.push(this) }
  observe(el) { this.observed.push(el) }
  unobserve() {}
  disconnect() { this.observed = [] }
  trigger() { this.callback([]) }
}
window.ResizeObserver = FakeResizeObserver
globalThis.ResizeObserver = FakeResizeObserver

Element.prototype.scrollIntoView = function () {}
