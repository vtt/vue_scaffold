// The socket transport (frontend/transport.js): axios requests as ActionCable
// commands, with a fake consumer standing in for the socket.
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import axios from 'axios'
import { createCableTransport, legacyParamsSerializer } from '../../frontend/transport'

// The HTTP adapter the transport falls back to (axios's xhr/fetch), stubbed.
const http = vi.hoisted(() => ({ adapter: null }))
vi.mock('axios', async (importOriginal) => {
  const actual = await importOriginal()
  const getAdapter = () => (config) => http.adapter(config)
  return { ...actual, default: actual.default, getAdapter }
})
const httpAnswer = (fields = {}) => (config) => Promise.resolve({ data: '', status: 200, statusText: 'OK', headers: {}, config, ...fields })

// A consumer whose one subscription records what is performed; the test plays
// the server by calling its callbacks (connected, received, ...).
function fakeConsumer() {
  const consumer = {
    subscription: null,
    performed: [],
    connects: 0,
    connect() { this.connects++ },
    subscriptions: {
      create: (params, callbacks) => {
        consumer.subscription = { params, ...callbacks, perform: (action, data) => consumer.performed.push({ action, ...data }) }
        return consumer.subscription
      }
    }
  }
  return consumer
}

function setup(options = {}) {
  const consumer = fakeConsumer()
  const transport = createCableTransport(consumer, options)
  const client = axios.create({ adapter: transport.adapter, paramsSerializer: { serialize: legacyParamsSerializer } })
  return { consumer, transport, client }
}

const lastRequest = (consumer) => consumer.performed.filter((p) => p.action === 'request').at(-1)
const reply = (consumer, request, fields) => consumer.subscription.received({ id: request.id, ...fields })

describe('legacyParamsSerializer', () => {
  it('JSON-encodes objects, repeats arrays as key[], and skips null and undefined', () => {
    const query = legacyParamsSerializer({ _nesting_: { parent: 'projects', id: 7 }, ids: [ 1, 2 ], q: 'a b', none: null, missing: undefined })
    expect(query).toBe('_nesting_=%7B%22parent%22:%22projects%22,%22id%22:7%7D&ids[]=1&ids[]=2&q=a+b')
  })

  it('sends dates as ISO strings', () => {
    expect(legacyParamsSerializer({ at: new Date(Date.UTC(2026, 11, 1, 12)) })).toBe('at=2026-12-01T12:00:00.000Z')
  })
})

describe('createCableTransport', () => {
  beforeEach(() => { document.head.innerHTML = ''; http.adapter = vi.fn(httpAnswer()) })
  afterEach(() => { vi.useRealTimers() })

  it('holds requests until the socket connects, then sends them as commands', async () => {
    const { consumer, client } = setup()
    const promise = client.get('/en/projects', { params: { _pagination_: { page: 2 } }, headers: { 'vs-navbar-cache-key': 'n1' } })
    expect(consumer.subscription.params).toEqual({ channel: 'VueScaffold::ScaffoldChannel' })
    expect(lastRequest(consumer)).toBeUndefined() // not connected yet

    consumer.subscription.connected()
    const request = lastRequest(consumer)
    expect(request).toMatchObject({ path: '/en/projects', method: 'GET', params: { _pagination_: '{"page":2}' }, navbar_cache_key: 'n1' })

    reply(consumer, request, { status: 200, json: { rows: [] }, headers: { 'vs-status': 'Displaying projects' } })
    const response = await promise
    expect(response.data).toEqual({ rows: [] })
    expect(response.headers['vs-status']).toBe('Displaying projects')
  })

  it('merges the query string, params and a JSON body into the command params', async () => {
    const { consumer, transport, client } = setup()
    transport.reconnect() // opens the socket
    consumer.subscription.connected()
    const promise = client.post('/en/projects?locale=en', { record: { name: 'Big' } }, { params: { _xhr_: 1 } })
    const request = lastRequest(consumer)
    expect(request).toMatchObject({ method: 'POST', path: '/en/projects', params: { locale: 'en', _xhr_: '1', record: { name: 'Big' } } })
    reply(consumer, request, { status: 201, json: { id: 'a' } })
    expect((await promise).status).toBe(201)
  })

  it('rejects an error status with the reply as the response', async () => {
    const { consumer, client } = setup()
    const promise = client.put('/en/projects/1', { lock_version: 3 })
    consumer.subscription.connected()
    reply(consumer, lastRequest(consumer), { status: 409, json: { error: 'changed by someone else' } })
    const error = await promise.catch((e) => e)
    expect(error.response.status).toBe(409)
    expect(error.response.data).toEqual({ error: 'changed by someone else' })
  })

  it('repeats an answer of 405 over HTTP (downloads, logout, import)', async () => {
    const { consumer, client } = setup()
    http.adapter = vi.fn(httpAnswer({ data: 'file contents' }))
    const promise = client.get('/en/projects/export')
    consumer.subscription.connected()
    reply(consumer, lastRequest(consumer), { status: 405 })
    expect((await promise).data).toBe('file contents')
    expect(http.adapter).toHaveBeenCalledOnce()
    expect(http.adapter.mock.calls[0][0].url).toBe('/en/projects/export')
  })

  it('sends uploads (FormData) and { vsTransport: "http" } requests over HTTP, not the socket', async () => {
    const { consumer, client } = setup()
    const data = new FormData()
    data.append('files[]', new Blob([ 'x' ]), 'x.json')
    await client.post('/en/projects/import', data)
    await client.post('/sessions', { login: 'a' }, { vsTransport: 'http' })
    expect(http.adapter.mock.calls.map(([ config ]) => config.url)).toEqual([ '/en/projects/import', '/sessions' ])
    expect(consumer.subscription).toBeNull() // never needed the socket
  })

  it('a login over HTTP opens the socket', async () => {
    const { consumer, client } = setup()
    http.adapter = vi.fn(httpAnswer({ headers: { 'vs-session-login': 'admin' } }))
    await client.post('/sessions', { login: 'admin' }, { vsTransport: 'http' })
    expect(consumer.subscription).not.toBeNull()
  })

  it('answers 401 with the login endpoints from the meta tags when the server refuses the socket', async () => {
    document.head.innerHTML = '<meta name="vs-session-url" content="/sessions"><meta name="vs-session-sso" content="/sessions/sso">'
    const { consumer, client } = setup()
    const waiting = client.get('/en/projects')
    consumer.subscription.rejected()
    const error = await waiting.catch((e) => e)
    expect(error.response.status).toBe(401)
    expect(error.response.headers['vs-session-url']).toBe('/sessions')
    expect(error.response.headers['vs-session-sso']).toBe('/sessions/sso')
    // until reconnect(), later requests fail at once
    expect((await client.get('/en/groups').catch((e) => e)).response.status).toBe(401)
  })

  it('reconnects after a login and sends again', async () => {
    const { consumer, transport, client } = setup()
    client.get('/en/projects').catch(() => {})
    consumer.subscription.rejected()
    transport.reconnect()
    expect(consumer.connects).toBe(1)
    const promise = client.get('/en/projects')
    consumer.subscription.connected()
    reply(consumer, lastRequest(consumer), { status: 200, json: {} })
    expect((await promise).status).toBe(200)
  })

  it('a sign-in with the socket open (a visitor on public models) opens it afresh: the session is new', () => {
    const { consumer, transport, client } = setup()
    consumer.connection = { reopens: 0, reopen() { this.reopens++ } }
    client.get('/en/posts').catch(() => {})
    consumer.subscription.connected()
    transport.reconnect()
    expect([ consumer.connection.reopens, consumer.connects ]).toEqual([ 1, 0 ])
  })

  it('a dropped connection repeats unanswered GETs and fails the others (they may have been applied)', async () => {
    const { consumer, client } = setup()
    const get = client.get('/en/projects')
    const post = client.post('/en/projects', { name: 'x' })
    consumer.subscription.connected()
    expect(consumer.performed.filter((p) => p.action === 'request')).toHaveLength(2)

    consumer.subscription.disconnected({ willAttemptReconnect: true })
    expect((await post.catch((e) => e)).message).toBe('Connection lost')

    consumer.subscription.connected()
    const resent = lastRequest(consumer)
    expect(resent).toMatchObject({ method: 'GET', path: '/en/projects' })
    reply(consumer, resent, { status: 200, json: { again: true } })
    expect((await get).data).toEqual({ again: true })
  })

  it('a connection closed for good ends the session', async () => {
    const onSessionEnded = vi.fn()
    const { consumer, client } = setup({ onSessionEnded })
    const get = client.get('/en/projects')
    consumer.subscription.connected()
    consumer.subscription.disconnected({ willAttemptReconnect: false })
    expect(onSessionEnded).toHaveBeenCalledOnce()
    expect((await get.catch((e) => e)).response.status).toBe(401) // repeated, then refused: not logged in
  })

  it('times out a request nobody answers', async () => {
    vi.useFakeTimers()
    const { consumer, client } = setup()
    const promise = client.get('/en/projects', { timeout: 1000 })
    consumer.subscription.connected()
    vi.advanceTimersByTime(1000)
    expect((await promise.catch((e) => e)).message).toBe('Request timed out')
  })

  describe('live signals', () => {
    let signals
    const listener = (e) => signals.push(e.detail)
    beforeEach(() => { signals = []; window.addEventListener('vs:signal', listener) })
    afterEach(() => window.removeEventListener('vs:signal', listener))

    it('passes on every change, marking those made through this connection (own) with the screen that made them', () => {
      const { consumer, client } = setup()
      client.get('/x').catch(() => {})
      const received = consumer.subscription.received
      received({ type: 'hello', by: 'me' })
      received({ type: 'change', model: 'Project', id: 1, action: 'updated', by: 'someone', view: null })
      received({ type: 'change', model: 'Project', id: 2, action: 'updated', by: 'me', view: 'list-1' })
      received({ type: 'permissions' })
      expect(signals).toEqual([
        { type: 'change', model: 'Project', id: 1, action: 'updated', by: 'someone', view: null, own: false },
        { type: 'change', model: 'Project', id: 2, action: 'updated', by: 'me', view: 'list-1', own: true },
        { type: 'permissions', own: false }
      ])
    })

    it("names the requesting screen (vs-id) in its commands, so its changes' signals carry it", async () => {
      const { consumer, transport, client } = setup()
      transport.reconnect()
      consumer.subscription.connected()
      client.put('/en/users/1', { name: 'Jane' }, { headers: { 'vs-id': 'list-1' } }).catch(() => {})
      client.put('/en/users/1', { name: 'Jane' }).catch(() => {}) // a dialog: no screen
      const [ fromList, fromDialog ] = consumer.performed.filter((p) => p.action === 'request')
      expect(fromList.view).toBe('list-1')
      expect(fromDialog.view).toBeUndefined()
    })

    it('watches each model while a view shows it, telling the server once the views settle', () => {
      vi.useFakeTimers()
      const { consumer, transport, client } = setup()
      client.get('/x').catch(() => {})
      consumer.subscription.connected()
      const watches = () => consumer.performed.filter((p) => p.action === 'watch').map((p) => p.models)
      const stopProjects = transport.watch('Project')
      const stopTasks = transport.watch('Task')
      transport.watch('Project')
      vi.advanceTimersByTime(50)
      expect(watches().at(-1)).toEqual([ 'Project', 'Task' ])
      stopTasks()
      stopProjects()
      stopProjects() // a second call does nothing
      vi.advanceTimersByTime(50)
      expect(watches().at(-1)).toEqual([ 'Project' ]) // still shown by the third view
    })
  })
})
