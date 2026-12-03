// Files in file columns (VueScaffold::Attachments): sizes for reading, the
// checks a file input makes before sending one (the server makes them
// again), and reading a chosen file as it goes over the socket (base64).

// 1.2 MB, 340 KB, 12 bytes
export function formatSize(bytes) {
  if (bytes == null || bytes === '' || isNaN(Number(bytes))) return ''
  const n = Number(bytes)
  if (n < 1024) return `${n} ${n == 1 ? 'byte' : 'bytes'}`
  const units = [ 'KB', 'MB', 'GB' ]
  let value = n / 1024
  let unit = 0
  while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit++ }
  return `${value >= 10 ? Math.round(value) : value.toFixed(1)} ${units[unit]}`
}

// accept as the file input has it: extensions (.pdf), types (image/png) or families (image/*)
export function accepted(accept, file) {
  const items = String(accept || '').split(',').map((s) => s.trim().toLowerCase()).filter((s) => s)
  if (items.length == 0) return true
  const name = String(file.name || '').toLowerCase()
  const type = String(file.type || '').toLowerCase()
  return items.some((item) => {
    if (item.startsWith('.')) return name.endsWith(item)
    if (item.endsWith('/*')) return type.startsWith(item.slice(0, -1))
    return type == item
  })
}

// images the page may show (the server serves only these inline)
// kinds of file a search offers (VueScaffold::Attachments::FILE_TYPES)
// (scaffold.search.file_types.<kind>; these when it is missing)
export const FILE_TYPES = {
  image: 'Image', pdf: 'PDF', document: 'Document (Word, ...)', spreadsheet: 'Spreadsheet (Excel, CSV, ...)',
  presentation: 'Presentation', text: 'Text', archive: 'Archive (zip, ...)', audio: 'Audio', video: 'Video'
}
export const SIZE_UNITS = [ 'B', 'KB', 'MB', 'GB' ]

export const PREVIEWABLE = [ 'image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/avif' ]

// A chosen file as a form sends it: { filename, content_type, size, data (base64) }
export function readFile(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader()
    reader.onload = () => {
      const url = String(reader.result || '')
      resolve({ filename: file.name, content_type: file.type || null, size: file.size, data: url.slice(url.indexOf(',') + 1) })
    }
    reader.onerror = () => reject(reader.error)
    reader.readAsDataURL(file)
  })
}

// A file column shown as its picture in lists (options.image): true (48 x 48),
// a number (a square), or { width, height, placeholder } (placeholder: the
// picture for no file, a URL; NO_IMAGE when none); null when not shown so
export const IMAGE_SIZE = 48
export function imageOptions(options) {
  const image = options && options.image
  if (!image) return null
  if (image === true) return { width: IMAGE_SIZE, height: IMAGE_SIZE, placeholder: null }
  if (typeof image == 'number') return { width: image, height: image, placeholder: null }
  if (typeof image != 'object') return null
  const size = (n) => (Number(n) > 0 ? Number(n) : null)
  const width = size(image.width) || size(image.height) || IMAGE_SIZE
  const height = size(image.height) || size(image.width) || IMAGE_SIZE
  return { width, height, placeholder: image.placeholder || null }
}

// "no image": a picture frame with a mountain and a sun, crossed out, in grey
export const NO_IMAGE = 'data:image/svg+xml,' + encodeURIComponent(
  '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">' +
  '<rect width="64" height="64" rx="6" fill="#eef0f2"/>' +
  '<rect x="14" y="18" width="36" height="28" rx="3" fill="none" stroke="#a7adb4" stroke-width="2.5"/>' +
  '<circle cx="24" cy="27" r="3.5" fill="#a7adb4"/>' +
  '<path d="M16 44l10-10 7 7 5-5 10 8" fill="none" stroke="#a7adb4" stroke-width="2.5" stroke-linejoin="round"/>' +
  '<path d="M12 52L52 12" stroke="#a7adb4" stroke-width="2.5" stroke-linecap="round"/>' +
  '</svg>')
