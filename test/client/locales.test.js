// The user menu's Language entries open the same page in another language.
import { describe, it, expect } from 'vitest'
import { localizedPath } from '../../frontend/locales'

describe('localizedPath', () => {
  const locales = [ 'en', 'vi' ]
  it('swaps the locale segment, or adds one', () => {
    expect(localizedPath('/en/admin/users', 'vi', locales)).toBe('/vi/admin/users')
    expect(localizedPath('/vi/admin', 'en', locales)).toBe('/en/admin')
    expect(localizedPath('/admin/users', 'vi', locales)).toBe('/vi/admin/users')
    expect(localizedPath('/', 'vi', locales)).toBe('/vi/')
    expect(localizedPath('/fr/admin', 'vi', locales)).toBe('/vi/fr/admin') // not a language here: a path segment
  })
})
