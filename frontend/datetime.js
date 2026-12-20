// Dates and times between the server and the browser's pickers.
//
//   date      '2026-12-24': a calendar day, never shifted by a time zone
//   time      '15:30' (a time column comes as '2000-01-01T15:30:00.000Z'):
//             a time of day, never shifted either
//   datetime  '2026-12-24T21:30:00.000Z': a moment; shown and picked in the
//             browser's local time, sent back as that moment (UTC)

const pad = (n) => String(n).padStart(2, '0')

// the picker's value (<input type="date" | "time" | "datetime-local">)
export function toInput(kind, value) {
  if (value == null || value === '') return ''
  const text = String(value)
  if (kind == 'date') return text.slice(0, 10)
  if (kind == 'time') return (text.includes('T') ? text.split('T')[1] : text).slice(0, 5)
  const d = new Date(text)
  if (isNaN(d)) return ''
  // the year in four digits: one typed digit by digit passes through 0002, 0020, ...
  return `${String(d.getFullYear()).padStart(4, '0')}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`
}

// what goes back to the server for a picker's value ('' : none)
export function fromInput(kind, text) {
  if (text == null || text === '') return null
  if (kind != 'datetime') return text
  const d = new Date(text) // a local date-time
  return isNaN(d) ? null : d.toISOString()
}

// a value for reading (lists, Properties, read-only fields), in the browser's locale
export function display(kind, value) {
  if (value == null || value === '') return ''
  const text = String(value)
  if (kind == 'date') {
    const [ y, m, d ] = text.slice(0, 10).split('-').map(Number)
    return y ? new Date(y, m - 1, d).toLocaleDateString() : text
  }
  if (kind == 'time') {
    const [ h, min ] = toInput('time', text).split(':').map(Number)
    return isNaN(h) ? text : new Date(2000, 0, 1, h, min).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })
  }
  const d = new Date(text)
  return isNaN(d) ? text : d.toLocaleString()
}

// a date-time for a list cell or a field: [date, time] in the browser's
// locale, each kept whole (VsOutputDatetime: on one line where there's room,
// else the time under the date, never broken in three); a value it can't
// read, as it is, alone
export function displayParts(value) {
  if (value == null || value === '') return []
  const d = new Date(String(value))
  if (isNaN(d)) return [ String(value) ]
  const full = d.toLocaleString() // (the locale's own order and separator: "12/24/2026, 3:30:00 PM")
  const time = d.toLocaleTimeString()
  const at = full.lastIndexOf(time)
  if (at <= 0 || at + time.length != full.length) return [ full ] // (a locale putting the time first: as it is, one part)
  return [ full.slice(0, at).trimEnd(), time ]
}

// the browser's time zone (IANA name), sent with requests: the server reads
// date-time search values in it
export function browserTimeZone() {
  try { return Intl.DateTimeFormat().resolvedOptions().timeZone || null } catch (e) { return null }
}
