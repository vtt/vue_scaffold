// Passkeys (WebAuthn) in the browser: the ceremonies against the gem's
// endpoints (VueScaffold::SessionsController), shared by the login dialog,
// the sign-in pages (which embed this file as is) and an app's own screens
// (import { passkeySignIn } from 'vue_scaffold/passkeys.js').
//
//   passkeySignIn({ optionsUrl, signInUrl, conditional, signal })
//     -> { status, data }: 200 signed in ({ login, name, redirect }), else
//        the server's refusal (403, 406, 423), 0 for no passkey picked
//        (cancelled, not supported, nothing on the device)
//   passkeyRegister({ optionsUrl, registerUrl })
//     -> { status, data }: 200 added ({ passkeys }), 401 confirm first,
//        422 refused, 0 cancelled or not supported
// The server's options and the device's answer travel as JSON (base64url
// for binary), as the WebAuthn JSON forms define them.

export function passkeysSupported() {
  return typeof window !== 'undefined' && !!window.PublicKeyCredential && !!(navigator.credentials && navigator.credentials.get)
}

// whether the browser offers passkeys in a login field's autofill (conditional mediation)
export async function passkeyAutofill() {
  try { return passkeysSupported() && !!PublicKeyCredential.isConditionalMediationAvailable && await PublicKeyCredential.isConditionalMediationAvailable() } catch (e) { return false }
}

function fromBase64url(text) {
  const base64 = String(text).replace(/-/g, '+').replace(/_/g, '/')
  const padded = base64 + '==='.slice((base64.length + 3) % 4)
  const binary = atob(padded)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i)
  return bytes.buffer
}

function toBase64url(buffer) {
  const bytes = new Uint8Array(buffer)
  let binary = ''
  for (let i = 0; i < bytes.length; i++) binary += String.fromCharCode(bytes[i])
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

function requestOptions(json) {
  if (PublicKeyCredential.parseRequestOptionsFromJSON) return PublicKeyCredential.parseRequestOptionsFromJSON(json)
  return Object.assign({}, json, { challenge: fromBase64url(json.challenge),
    allowCredentials: (json.allowCredentials || []).map((c) => Object.assign({}, c, { id: fromBase64url(c.id) })) })
}

function creationOptions(json) {
  if (PublicKeyCredential.parseCreationOptionsFromJSON) return PublicKeyCredential.parseCreationOptionsFromJSON(json)
  return Object.assign({}, json, { challenge: fromBase64url(json.challenge), user: Object.assign({}, json.user, { id: fromBase64url(json.user.id) }),
    excludeCredentials: (json.excludeCredentials || []).map((c) => Object.assign({}, c, { id: fromBase64url(c.id) })) })
}

// the device's answer as JSON (the browser's own toJSON, else built here)
function credentialJSON(credential) {
  if (typeof credential.toJSON === 'function') { try { return credential.toJSON() } catch (e) { /* (built below) */ } }
  const r = credential.response
  const response = { clientDataJSON: toBase64url(r.clientDataJSON) }
  if (r.attestationObject) {
    response.attestationObject = toBase64url(r.attestationObject)
    if (r.getTransports) response.transports = r.getTransports()
  } else {
    response.authenticatorData = toBase64url(r.authenticatorData)
    response.signature = toBase64url(r.signature)
    if (r.userHandle) response.userHandle = toBase64url(r.userHandle)
  }
  return { id: credential.id, rawId: toBase64url(credential.rawId), type: credential.type, response,
           clientExtensionResults: credential.getClientExtensionResults ? credential.getClientExtensionResults() : {},
           authenticatorAttachment: credential.authenticatorAttachment || undefined }
}

// What the browser says of its device beyond its User-Agent (client hints:
// the real platform and its version, Windows 11 apart from 10, the model,
// the brand: Chrome, Edge, Brave), and whether it's touch first: a device's
// name for people to read (VueScaffold::UserAgent), never a decision
export async function deviceHints() {
  const hints = {}
  try {
    const data = navigator.userAgentData
    if (data) {
      Object.assign(hints, { platform: data.platform, mobile: data.mobile, brands: data.brands })
      if (data.getHighEntropyValues) Object.assign(hints, await data.getHighEntropyValues([ 'platformVersion', 'model', 'fullVersionList' ]))
    }
  } catch (e) { /* (none offered: the User-Agent alone) */ }
  try {
    hints.touch = navigator.maxTouchPoints > 0 && window.matchMedia('(pointer: coarse)').matches
    hints.small = Math.min(window.screen.width, window.screen.height) < 600
  } catch (e) { /* (unknown) */ }
  return hints
}

async function postJSON(url, body) {
  const token = document.querySelector('meta[name="csrf-token"]')
  const response = await fetch(url, {
    method: 'POST', credentials: 'same-origin',
    headers: Object.assign({ 'Content-Type': 'application/json', Accept: 'application/json' }, token ? { 'X-CSRF-Token': token.content } : {}),
    body: JSON.stringify(body || {})
  })
  let data = null
  try { data = await response.json() } catch (e) { data = null }
  return { status: response.status, data: data || {} }
}

// a cancelled or refused prompt (the person closed it, nothing on the device): no passkey picked
const NOT_PICKED = { status: 0, data: {} }

export async function passkeySignIn({ optionsUrl, signInUrl, conditional = false, signal = undefined } = {}) {
  if (!passkeysSupported()) return NOT_PICKED
  const options = await postJSON(optionsUrl)
  if (options.status !== 200) return options
  let credential
  try {
    credential = await navigator.credentials.get(Object.assign({ publicKey: requestOptions(options.data) }, conditional ? { mediation: 'conditional' } : {}, signal ? { signal } : {}))
  } catch (e) {
    return NOT_PICKED
  }
  if (!credential) return NOT_PICKED
  return postJSON(signInUrl, { credential: credentialJSON(credential), device: await deviceHints() })
}

// Confirming it's them with one of their passkeys (before a sensitive
// change): as signing in, against the confirm endpoints
//   -> { status, data }: 200 confirmed, 403 refused, 423 locked, 0 none picked
export function passkeyConfirm({ optionsUrl, confirmUrl } = {}) {
  return passkeySignIn({ optionsUrl, signInUrl: confirmUrl })
}

export async function passkeyRegister({ optionsUrl, registerUrl } = {}) {
  if (!passkeysSupported()) return NOT_PICKED
  const options = await postJSON(optionsUrl)
  if (options.status !== 200) return options
  let credential
  try {
    credential = await navigator.credentials.create({ publicKey: creationOptions(options.data) })
  } catch (e) {
    return NOT_PICKED
  }
  if (!credential) return NOT_PICKED
  return postJSON(registerUrl, { credential: credentialJSON(credential), device: await deviceHints() })
}
