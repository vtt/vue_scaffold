// A client action (mountVueScaffold({ actions })) gets the list's path as
// url, never its query: a list a searched menu entry opened has its search
// in data.url ('/en/projects?_searching_=...'), and paths built from url
// (`${url}/${row.id}/archive`) would carry it in the middle.
import { describe, it, expect, vi } from 'vitest'
import VsScaffold from '../../frontend/components/VsScaffold.vue'

vi.mock('../../frontend/components/VsEditor.vue', () => ({ default: { name: 'vs-editor', render: () => null } }))
vi.mock('../../frontend/components/inputs/VsInputOTP.vue', () => ({ default: { name: 'vs-input-otp', render: () => null } }))

const settle = () => new Promise((resolve) => setTimeout(resolve, 0))

function list(url, handler) {
  return {
    data: { url: url },
    scaffold: { config: { model: 'Project', route_path: '/en/projects' } },
    $actions: { archive_now: handler },
    $http: vi.fn(), $dialog: { alert: vi.fn() },
    $i18n: { translate: (scope, key, fallback) => fallback },
    refresh: vi.fn()
  }
}

describe('VsScaffold client actions', () => {
  it("the context's url is the list's path, with or without a search in the list's URL", async () => {
    for (const url of [ '/en/projects?_searching_=%7B%22columns%22%3A%7B%7D%7D', '/en/projects' ]) {
      const handler = vi.fn()
      const vm = list(url, handler)
      VsScaffold.methods.perform_client_action.call(vm, { client: 'archive_now', name: 'archive_now' }, 'member', { id: 7 }, [])
      await settle()
      expect(handler).toHaveBeenCalledTimes(1)
      expect(handler.mock.calls[0][0].url).toBe('/en/projects')
      const context = handler.mock.calls[0][0]
      expect(context.records).toEqual([ { id: 7 } ])
      expect([ context.action, context.type, context.row, context.model, context.scaffold ]).toEqual([ 'archive_now', 'member', { id: 7 }, 'Project', vm ])
      expect(context.http).toBe(vm.$http)
      context.refresh()
      expect(vm.refresh).toHaveBeenCalledTimes(1)
    }
  })
})
