// Every HTML the client renders goes through sanitizeHtml: markup stays,
// scripts, event handlers and javascript: links go (a user's name, a note,
// a translation or a host column hook can't run script in another browser).
import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { sanitizeHtml, isLocalPath, sameSite } from '../../frontend/sanitize'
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

  it('no style sheets, forms or inputs, named targets, or styles that move things over the page', () => {
    expect(sanitizeHtml('<style>body{display:none}</style>hi')).toBe('hi')
    expect(sanitizeHtml('<form action="https://evil.example"><input name="password"><button>Go</button></form>')).toBe('Go')
    expect(sanitizeHtml('<a href="/x" target="login">x</a>')).toBe('<a href="/x">x</a>')
    expect(sanitizeHtml('<span style="color: red; position: fixed; top: 0">x</span>')).toBe('<span style="color: red">x</span>')
    expect(sanitizeHtml('<div style="position:absolute;width:100vw">x</div>')).toBe('<div>x</div>')
  })

  it("tells this site's paths from another site's", () => {
    expect(isLocalPath('/en/projects')).toBe(true)
    for (const bad of [ '//evil.example', '/\\evil.example', '/\tevil', 'https://evil.example', 'javascript:x', '', null ]) expect(isLocalPath(bad)).toBe(false)
    expect(sameSite(window.location.origin + '/en/x')).toBe(true)
    expect(sameSite('https://evil.example/en/x')).toBe(false)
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

