// An upload refused or failed (an import, a file): said why, never nothing.
// A file too big for the server (413: a proxy's limit, before the app sees it)
// says so; the app's own message shows as it is.
import { describe, it, expect, vi } from 'vitest'
import VsContextMenu from '../../frontend/components/VsContextMenu.vue'

function vm() {
  return { $emit: vi.fn(), $dialog: { alert: vi.fn() }, $i18n: { translate: (_c, _k, fallback) => fallback } }
}

describe('VsContextMenu upload_failed', () => {
  it('a file too big for the server: says so', () => {
    const it = vm()
    VsContextMenu.methods.upload_failed.call(it, { response: { status: 413, data: '<html>413</html>' } })
    expect(it.$dialog.alert).toHaveBeenCalledWith('Upload failed', 'The file is larger than the server accepts (its upload limit).', 'is-danger')
  })

  it("the app's message as it is; other failures with their status; a sign-in asked for, nothing more", () => {
    const it = vm()
    VsContextMenu.methods.upload_failed.call(it, { response: { status: 422, data: { _message_: { label: 'Import failed', text: 'bad key', css_class: 'is-danger' } } } })
    expect(it.$dialog.alert).toHaveBeenLastCalledWith('Import failed', 'bad key', 'is-danger')
    VsContextMenu.methods.upload_failed.call(it, { response: { status: 502, data: '' } })
    expect(it.$dialog.alert).toHaveBeenLastCalledWith('Upload failed', 'The server refused the file (502)', 'is-danger')
    const count = it.$dialog.alert.mock.calls.length
    VsContextMenu.methods.upload_failed.call(it, { response: { status: 401, data: {} } })
    expect(it.$dialog.alert.mock.calls.length).toBe(count)
  })
})
