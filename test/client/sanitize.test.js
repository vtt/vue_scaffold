// Every HTML the client renders goes through sanitizeHtml: markup stays,
// scripts, event handlers and javascript: links go (a user's name, a note,
// a translation or a host column hook can't run script in another browser).
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { sanitizeHtml } from '../../frontend/sanitize'
import VsOutputString from '../../frontend/components/outputs/VsOutputString.vue'
import { createGlobals } from '../../frontend/globals'

const { $util } = createGlobals()

describe('sanitizeHtml', () => {
  it('keeps markup and removes what runs script', () => {
    expect(sanitizeHtml('<b>Bold</b><br><a href="/x" target="_blank">link</a>')).toBe('<b>Bold</b><br><a href="/x" target="_blank" rel="noopener noreferrer">link</a>')
    expect(sanitizeHtml('<img src=x onerror=alert(1)>')).toBe('<img src="x">')
    expect(sanitizeHtml('<script>alert(1)</script>hi')).toBe('hi')
    expect(sanitizeHtml('<a href="javascript:alert(1)">x</a>')).toBe('<a>x</a>')
    expect(sanitizeHtml(null)).toBe('')
    expect(sanitizeHtml(42)).toBe('42')
  })

  it('keeps YouTube videos only', () => {
    expect(sanitizeHtml('<iframe src="https://www.youtube-nocookie.com/embed/abc" allowfullscreen></iframe>')).toContain('youtube-nocookie.com/embed/abc')
    expect(sanitizeHtml('<iframe src="https://evil.example/embed/abc"></iframe>')).toBe('')
  })
})

describe('components render sanitized HTML', () => {
  it('a string output marked html_safe', () => {
    const wrapper = mount(VsOutputString, { global: { mocks: { $util } }, props: { data: { html_safe: true, value: 'Hi <img src=x onerror="window.pwned=1">' } } })
    expect(wrapper.html()).not.toContain('onerror')
    expect(wrapper.html()).toContain('<img src="x">')
  })

})

