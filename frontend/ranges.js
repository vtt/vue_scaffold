// Ranges (PostgreSQL int4range, numrange, daterange, tsrange, ...): the
// server sends { from, to, exclusive } (an open end null; a discrete range's
// end inclusive), and takes the same back.
import { display } from './datetime'

// a bound as it reads: a date or date-time in the browser's locale
export function boundText(kind, value) {
  if (value == null || value === '') return ''
  return [ 'date', 'datetime' ].includes(kind) ? display(kind, value) : String(value)
}

// 1 – 10, from 5, until 10; translate(key, fallback) for the words
export function formatRange(kind, value, translate = (key, fallback) => fallback) {
  if (!value || typeof value != 'object' || (value.from == null && value.to == null)) return ''
  const from = boundText(kind, value.from)
  const to = boundText(kind, value.to)
  const fill = (text, values) => text.replace(/%\{(\w+)\}/g, (_, name) => values[name])
  if (value.from == null) return fill(translate('texts.range_until', 'until %{to}'), { to })
  if (value.to == null) return fill(translate('texts.range_from', 'from %{from}'), { from })
  return `${from} – ${to}${value.exclusive ? ' ' + translate('texts.range_exclusive', '(end excluded)') : ''}`
}
