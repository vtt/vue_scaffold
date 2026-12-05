// Transport for the scaffold client: axios requests go over the ActionCable
// socket (VueScaffold::ScaffoldChannel). Interceptors, defaults and call sites
// stay plain axios.
//
// The server serves scaffold data only over the socket. HTTP is used for file
// uploads (FormData), requests marked { vsTransport: 'http' } (login, password
// reset) and requests the socket answers 405 (download, logout, import).
//
// Requests made while the socket connects (or reconnects) wait for it. When
// the session is not logged in (connection refused, closed for good, or a 401
// answer) they fail with a 401 carrying the login endpoints from the page's
// meta tags, which opens the login dialog; after a login the socket is opened
// again and waiting requests proceed.
import { AxiosError, AxiosHeaders, getAdapter } from 'axios'

const encode = (v) => encodeURIComponent(v)
  .replace(/%3A/gi, ':').replace(/%24/g, '$').replace(/%2C/gi, ',')
  .replace(/%20/g, '+').replace(/%5B/gi, '[').replace(/%5D/gi, ']').replace(/%40/gi, '@')

// Where the socket connects: config.cable_path (under the gem's mount path,
// e.g. /admin/ws), from the page's vs-cable meta tag.
export function cablePathFromPage() {
  const meta = document.querySelector('meta[name="vs-cable"]')
  return (meta && meta.getAttribute('content')) || '/ws'
}

// Query string as axios 0.19 built it, which the server expects: object
// values JSON-encoded (_nesting_, _pagination_, _searching_, _sorting_, ...),
// arrays as key[]=v. (axios 1.x would send _nesting_[parent]=... instead.)
export function legacyParamsSerializer(params) {
  const parts = []
  Object.entries(params || {}).forEach(([key, val]) => {
    if (val === null || typeof val === 'undefined') return
    const isArray = Array.isArray(val)
    const k = isArray ? `${key}[]` : key
    ;(isArray ? val : [ val ]).forEach((v) => {
      if (v instanceof Date) v = v.toISOString()
      else if (v !== null && typeof v === 'object') v = JSON.stringify(v)
      parts.push(`${encode(k)}=${encode(v)}`)
    })
  })
  return parts.join('&')
}

// The same values as the server would receive them from that query string.
function queryParams(params) {
  const out = {}
  Object.entries(params || {}).forEach(([key, val]) => {
    if (val === null || typeof val === 'undefined') return
    const norm = (v) => (v instanceof Date ? v.toISOString() : (v !== null && typeof v === 'object' ? JSON.stringify(v) : String(v)))
    out[key] = Array.isArray(val) ? val.map(norm) : norm(val)
  })
  return out
}

function meta(name) {
  const el = document.querySelector(`meta[name="${name}"]`)
  return el ? el.getAttribute('content') : null
}

export function createCableTransport(consumer, { channel = 'VueScaffold::ScaffoldChannel', onSessionEnded } = {}) {
  const http = getAdapter([ 'xhr', 'fetch' ])
  const pending = new Map()      // sent commands awaiting their reply, by id
  const waiting = []             // commands waiting for the socket
  let subscription = null
  let ready = false
  let ended = false              // not logged in: commands fail with 401 until reconnect()
  let seq = 0
  let origin = null              // this connection's token (signals for our own changes carry it)
  const watched = new Map()      // model name -> number of views showing it
  let watchTimer = null

  function loginRequired(config) {
    const headers = new AxiosHeaders()
    ;[ 'vs-session-url', 'vs-session-sso', 'vs-session-reset-password' ].forEach((h) => { const v = meta(h); if (v) headers.set(h, v) })
    const response = { data: '', status: 401, statusText: 'Unauthorized', headers, config, request: { transport: 'cable' } }
    return new AxiosError('Request failed with status code 401', AxiosError.ERR_BAD_REQUEST, config, null, response)
  }

  function endSession() {
    ready = false
    ended = true
    waiting.splice(0).forEach((entry) => { clearTimeout(entry.timer); entry.reject(loginRequired(entry.config)) })
  }

  function subscribe() {
    if (subscription) return
    subscription = consumer.subscriptions.create({ channel }, {
      connected() {
        ready = true
        ended = false
        sendWatch()
        waiting.splice(0).forEach(send)
      },
      rejected() { endSession() },
      disconnected({ willAttemptReconnect } = {}) {
        ready = false
        // Unanswered commands: GETs are repeated once the socket is back;
        // others fail, since they may already have been applied.
        pending.forEach((entry, id) => {
          pending.delete(id)
          if (entry.config.method === 'get') waiting.push(entry)
          else { clearTimeout(entry.timer); entry.reject(new AxiosError('Connection lost', AxiosError.ERR_NETWORK, entry.config)) }
        })
        // The server closed it for good (not logged in, idle, logged out,
        // disabled user).
        if (!willAttemptReconnect) {
          endSession()
          if (onSessionEnded) onSessionEnded()
        }
      },
      received(reply) {
        if (reply.type === 'hello') { origin = reply.by; return }
        if (reply.type) {
          // live update: { type: 'change', model, id, action, view } or { type: 'permissions' }
          // own: a change made through this connection; the screen that made
          // it (view) skips it, other screens here still refresh (a change
          // made in a dialog shown in a list)
          const own = !!(reply.by && reply.by === origin)
          window.dispatchEvent(new CustomEvent('vs:signal', { detail: { ...reply, own } }))
          return
        }
        const entry = pending.get(reply.id)
        if (!entry) return
        pending.delete(reply.id)
        clearTimeout(entry.timer)
        settle(entry, reply)
      }
    })
  }

  // Opens the socket again, e.g. after a login. A sign-in gives the browser
  // a new session: a socket still open (a visitor's, on public models) is
  // opened afresh, so it runs as the signed-in user.
  function reconnect() {
    ended = false
    if (!subscription) subscribe()
    else if (ready && consumer.connection && consumer.connection.reopen) consumer.connection.reopen()
    else if (!ready) consumer.connect()
  }

  function sendWatch() {
    if (ready && subscription) subscription.perform('watch', { models: [ ...watched.keys() ] })
  }

  // A view shows a model: receive its change signals until the returned
  // function is called.
  function watch(model) {
    if (!model) return () => {}
    watched.set(model, (watched.get(model) || 0) + 1)
    clearTimeout(watchTimer); watchTimer = setTimeout(sendWatch, 50)
    let active = true
    return () => {
      if (!active) return
      active = false
      const n = (watched.get(model) || 1) - 1
      if (n <= 0) watched.delete(model); else watched.set(model, n)
      clearTimeout(watchTimer); watchTimer = setTimeout(sendWatch, 50)
    }
  }

  function settle({ config, resolve, reject }, reply) {
    if (reply.status === 405) return httpRequest(config).then(resolve, reject)
    if (reply.status === 401) return reject(loginRequired(config))
    const headers = new AxiosHeaders({ ...(reply.headers || {}) })
    ;[ 'vs-id', 'vs-xhr' ].forEach((h) => { if (config.headers && config.headers[h]) headers.set(h, config.headers[h]) })
    const response = { data: reply.json === null || typeof reply.json === 'undefined' ? '' : reply.json, status: reply.status,
                       statusText: reply.status_text || '', headers, config, request: { transport: 'cable' } }
    const valid = config.validateStatus ? config.validateStatus(response.status) : response.status >= 200 && response.status < 300
    if (valid) resolve(response)
    else reject(new AxiosError(`Request failed with status code ${response.status}`,
                               response.status >= 500 ? AxiosError.ERR_BAD_RESPONSE : AxiosError.ERR_BAD_REQUEST, config, null, response))
  }

  // The socket command for a request, or null if it goes over HTTP.
  function socketCommand(config) {
    if (config.vsCommand === 'ping') return { action: 'ping' }
    if (config.vsTransport === 'http' || config.data instanceof FormData) return null
    const url = new URL(config.url, window.location.origin)
    if (url.origin !== window.location.origin) return null
    let body = {}
    if (typeof config.data === 'string' && config.data.length) {
      try { body = JSON.parse(config.data) } catch (e) { return null }
    } else if (config.data && typeof config.data === 'object') body = config.data
    const params = { ...Object.fromEntries(url.searchParams), ...queryParams(config.params), ...body }
    const headers = config.headers || {}
    return { action: 'request', path: url.pathname, method: (config.method || 'get').toUpperCase(), params,
             navbar_cache_key: headers['vs-navbar-cache-key'], i18n_cache_key: headers['vs-i18n-cache-key'],
             view: headers['vs-id'], // the screen sending it: its changes' signals carry it
             time_zone: headers['vs-time-zone'] } // the browser's: date-time search values are read in it
  }

  function httpRequest(config) {
    return http(config).then((response) => {
      // logged in over HTTP (login form, SSO): open the socket
      if (!ready && response.headers && response.headers['vs-session-login']) reconnect()
      return response
    })
  }

  function send(entry) {
    const { action, ...command } = entry.command
    entry.id = `${Date.now().toString(36)}-${++seq}`
    pending.set(entry.id, entry)
    subscription.perform(action, { id: entry.id, ...command })
  }

  function adapter(config) {
    const command = socketCommand(config)
    if (!command) return httpRequest(config)
    subscribe()
    if (ended) return Promise.reject(loginRequired(config))
    return new Promise((resolve, reject) => {
      const entry = { config, command, resolve, reject }
      entry.timer = setTimeout(() => {
        pending.delete(entry.id)
        const i = waiting.indexOf(entry); if (i >= 0) waiting.splice(i, 1)
        reject(new AxiosError('Request timed out', AxiosError.ECONNABORTED, config))
      }, config.timeout || 60000)
      if (ready) send(entry); else waiting.push(entry)
    })
  }

  // A message to the channel itself (not a scaffold command), e.g. an
  // import's result seen: import_seen { id }. Dropped when not connected.
  function signal(action, data = {}) {
    if (ready && subscription) subscription.perform(action, data)
  }

  return { adapter, reconnect, watch, signal, isReady: () => ready }
}
