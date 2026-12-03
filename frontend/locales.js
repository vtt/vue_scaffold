// The same page in another language: the locale is the path's first segment
// (/en/admin/users), or none (/admin/users: the browser's language).
//   localizedPath('/en/admin/users', 'vi', [ 'en', 'vi' ])  // '/vi/admin/users'
//   localizedPath('/admin', 'vi', [ 'en', 'vi' ])           // '/vi/admin'
export function localizedPath(path, locale, locales) {
  const parts = String(path || '/').split('/')
  if (parts.length > 1 && (locales || []).includes(parts[1])) parts[1] = locale
  else parts.splice(1, 0, locale)
  return parts.join('/')
}
