// Every HTML the client renders (v-html) goes through sanitizeHtml first:
// values from the server can carry what users typed (a name, a note, a
// translation, a host model's column hook), so markup is kept but scripts,
// event handlers and javascript: links are removed (DOMPurify). Embedded
// videos (help pages, the editor's YouTube extension) stay, from YouTube only.
import DOMPurify from 'dompurify'

const VIDEO_SRC = /^https:\/\/(www\.)?(youtube\.com|youtube-nocookie\.com)\/embed\//

// a private instance: the hooks below don't change the host app's own
// DOMPurify.sanitize calls
let purify = null
function configure() {
  if (purify) return
  purify = DOMPurify(window)
  purify.addHook('uponSanitizeElement', (node, data) => {
    if (data.tagName === 'iframe' && !VIDEO_SRC.test(node.getAttribute('src') || '')) node.remove()
  })
  purify.addHook('afterSanitizeAttributes', (node) => {
    // a target only to open a new tab (no named windows), which can't reach back to this page
    if (node.hasAttribute('target') && node.getAttribute('target') !== '_blank') node.removeAttribute('target')
    if (node.tagName === 'A' && node.getAttribute('target') === '_blank') node.setAttribute('rel', 'noopener noreferrer')
    // styles that format text, never ones that move it over the page (as the
    // server's SafeHtml: no negative margins, viewport units, positioning)
    if (node.hasAttribute('style')) {
      const kept = node.getAttribute('style').split(';').filter((d) => !/^\s*position\s*:|margin[\w-]*\s*:.*-|\d\s*(vw|vh|vmin|vmax)\b|^\s*(top|left|right|bottom|inset|z-index)\s*:/i.test(d))
      const style = kept.join(';').trim()
      if (style) node.setAttribute('style', style)
      else node.removeAttribute('style')
    }
  })
}

// A path of this site: never //host or /\host (browsers read them as
// another site), no spaces or backslashes
export function isLocalPath(url) {
  url = String(url || '').trim()
  return /^\/(?![\/\\])/.test(url) && !/[\s\\]/.test(url)
}

// A page of this site: a local path, or a web address of this origin
export function sameSite(url) {
  if (isLocalPath(url)) return true
  try { return new URL(String(url).trim()).origin === window.location.origin } catch (e) { return false }
}

export function sanitizeHtml(value) {
  if (value === null || value === undefined) return ''
  configure()
  // (no style sheets, forms or inputs: nothing that can dress up as the
  // site's own fields or restyle the page)
  return purify.sanitize(String(value), {
    ADD_TAGS: ['iframe'],
    ADD_ATTR: ['target', 'allow', 'allowfullscreen', 'frameborder'],
    FORBID_TAGS: ['style', 'form', 'input', 'button', 'textarea', 'select', 'option']
  })
}
