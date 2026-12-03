// Durations between the server (a number of seconds; an interval column
// sends its seconds too) and VsDuration's "h:m:s".

export function fromSeconds(value) {
  if (value == null || value === '') return ''
  const total = Math.max(0, Math.round(Number(value)))
  if (isNaN(total)) return ''
  return `${Math.floor(total / 3600)}:${Math.floor((total % 3600) / 60)}:${total % 60}`
}

export function toSeconds(text) {
  if (text == null || text === '') return null
  const parts = String(text).split(':').map((p) => Number.parseInt(p, 10) || 0)
  if (parts.length != 3) return null
  return parts[0] * 3600 + parts[1] * 60 + parts[2]
}

// for reading: 1:30:00, 0:05:09 (hours as many as they are)
export function formatDuration(value) {
  if (value == null || value === '' || isNaN(Number(value))) return ''
  const total = Math.max(0, Math.round(Number(value)))
  const pad = (n) => String(n).padStart(2, '0')
  return `${Math.floor(total / 3600)}:${pad(Math.floor((total % 3600) / 60))}:${pad(total % 60)}`
}
