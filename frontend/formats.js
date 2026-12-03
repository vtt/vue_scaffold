// Values with a format of their own, checked as they are typed (the server
// checks them again: VueScaffold::Handler::FORMAT_CHECKS). A column's
// options give the format: format ('inet', 'cidr', 'macaddr', 'uuid', 'bit',
// 'bit_varying', from its database type), or url, color, tel (declared in
// vs_config).

const ipv4 = (text) => /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.test(text) && text.split('.').every((n) => Number(n) <= 255)

function ipv6(text) {
  if (!/^[0-9a-f:.]+$/i.test(text) || !text.includes(':')) return false
  try { new URL(`http://[${text}]/`); return true } catch (e) { return false }
}

// an address, with a prefix length (/24, /64) or not
function ip(text) {
  const [ address, prefix, extra ] = text.split('/')
  if (extra !== undefined) return false
  const v4 = ipv4(address)
  if (!v4 && !ipv6(address)) return false
  return prefix === undefined || (/^\d+$/.test(prefix) && Number(prefix) <= (v4 ? 32 : 128))
}

export const CHECKS = {
  inet: ip,
  cidr: (text) => ip(text), // the server also refuses host bits (192.168.1.5/24)
  macaddr: (text) => /^[0-9a-f]{2}([:-]?[0-9a-f]{2}){5}$|^[0-9a-f]{4}\.[0-9a-f]{4}\.[0-9a-f]{4}$/i.test(text),
  uuid: (text) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(text),
  url: (text) => { try { const u = new URL(text); return (u.protocol == 'http:' || u.protocol == 'https:') && !!u.hostname } catch (e) { return false } },
  color: (text) => /^#[0-9a-f]{6}$/i.test(text),
  tel: (text) => /^\+?[\d\s().\/-]{3,}$/.test(text),
  // bit(n): exactly n 0s and 1s (options.bit_length); bit varying(n): at most n
  bit: (text, options) => /^[01]+$/.test(text) && (options.bit_length == null || text.length == options.bit_length),
  bit_varying: (text, options) => /^[01]+$/.test(text) && (options.bit_length == null || text.length <= options.bit_length)
}

// the format a column's options give, or null
export function formatOf(options) {
  if (!options) return null
  if (options.format && CHECKS[options.format]) return options.format
  return [ 'url', 'color', 'tel' ].find((f) => options[f]) || null
}

// whether a value fits its format (no value: nothing to check)
export function fits(options, value) {
  const format = formatOf(options)
  if (!format || value == null || String(value).trim() === '') return true
  return CHECKS[format](String(value).trim(), options)
}
