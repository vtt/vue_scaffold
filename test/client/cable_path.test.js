// Where the client's socket connects: config.cable_path, from the page's
// vs-cable meta tag (under the gem's mount path, e.g. /admin/ws).
import { describe, it, expect } from 'vitest'
import { cablePathFromPage } from '../../frontend/transport'

describe('cablePathFromPage', () => {
  it('reads the vs-cable meta tag, else /ws', () => {
    document.head.innerHTML = ''
    expect(cablePathFromPage()).toBe('/ws')
    document.head.innerHTML = '<meta name="vs-cable" content="/admin/ws">'
    expect(cablePathFromPage()).toBe('/admin/ws')
  })
})
