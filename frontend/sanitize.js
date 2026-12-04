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
    // a link opening a new tab can't reach back to this page
    if (node.tagName === 'A' && node.getAttribute('target') === '_blank') node.setAttribute('rel', 'noopener noreferrer')
  })
}

export function sanitizeHtml(value) {
  if (value === null || value === undefined) return ''
  configure()
  return purify.sanitize(String(value), {
    ADD_TAGS: ['iframe'],
    ADD_ATTR: ['target', 'allow', 'allowfullscreen', 'frameborder']
  })
}
