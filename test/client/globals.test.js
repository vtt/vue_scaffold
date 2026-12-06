// The client's global properties (frontend/globals.js): $i18n, $dialog, $util.
import { describe, it, expect, vi } from 'vitest'
import { createGlobals } from '../../frontend/globals'

describe('$i18n.translate', () => {
  it('looks up a dotted key in a collection, with a fallback', () => {
    const { $i18n } = createGlobals()
    $i18n.data = { scaffold: { buttons: { save: 'Speichern' } } }
    expect($i18n.translate('scaffold', 'buttons.save', 'Save')).toBe('Speichern')
    expect($i18n.translate('scaffold', 'buttons.cancel', 'Cancel')).toBe('Cancel')
    expect($i18n.translate('security', 'texts.login', 'Login')).toBe('Login') // collection not loaded
  })
})

describe('$dialog', () => {
  it('alert shows a message with no buttons to answer', () => {
    const { $dialog } = createGlobals()
    $dialog.alert('Saved', 'All done')
    expect($dialog.data).toMatchObject({ label: 'Saved', text: 'All done', css_class: 'is-info', visible: true, resolve: null, reject: null })
  })

  it('confirm returns a promise settled by its buttons', async () => {
    const { $dialog } = createGlobals()
    const answer = $dialog.confirm('Delete', 'Delete this project?', 'Delete', 'Cancel', 'is-danger')
    expect($dialog.data).toMatchObject({ label: 'Delete', css_class: 'is-danger', visible: true })
    expect($dialog.data.resolve.label).toBe('Delete')
    expect($dialog.data.reject.label).toBe('Cancel')
    $dialog.data.resolve.action('yes')
    await expect(answer).resolves.toBe('yes')

    const refused = $dialog.confirm('Delete', 'Again?', 'Delete', 'Cancel')
    $dialog.data.reject.action('no')
    await expect(refused).rejects.toBe('no')
  })

  it('show takes the options the server sends (_dialog_)', () => {
    const { $dialog } = createGlobals()
    $dialog.show(null) // nothing to show
    expect($dialog.data.visible).toBeUndefined()
    $dialog.show({ label: 'Help', components: [ { type: 'text' } ] })
    expect($dialog.data).toMatchObject({ label: 'Help', components: [ { type: 'text' } ], visible: true })
  })
})

describe('$util', () => {
  const { $util } = createGlobals()

  it('test_email accepts addresses and refuses the rest', () => {
    expect($util.test_email('jane@example.org')).toBe(true)
    expect($util.test_email('Jane.Doe+tag@mail.example.co.uk')).toBe(true)
    expect($util.test_email('jane@')).toBe(false)
    expect($util.test_email('jane example.org')).toBe(false)
  })

  it('truncate shortens long text and marks the cut', () => {
    expect($util.truncate('short', 10)).toBe('short')
    expect($util.truncate('a long description', 7)).toBe('a long ...')
    expect($util.truncate(null, 5)).toBe('')
  })

  it('format_time_diff gives hh:mm:ss either way round', () => {
    const a = new Date(2026, 11, 1, 10, 0, 0)
    const b = new Date(2026, 11, 1, 11, 2, 3)
    expect($util.format_time_diff(a, b)).toBe('01:02:03')
    expect($util.format_time_diff(b, a)).toBe('01:02:03')
  })

  it('get_property reads a dotted path, null when missing', () => {
    expect($util.get_property({ a: { b: { c: 3 } } }, 'a.b.c')).toBe(3)
    expect($util.get_property({ a: {} }, 'a.b.c')).toBeNull()
  })

  it('generate_rotp_token makes 16 base32 characters (no 0, 1, 8 or 9)', () => {
    for (let i = 0; i < 20; i++) expect($util.generate_rotp_token()).toMatch(/^[A-Z2-7]{16}$/)
  })

  it('debounce calls once, after the calls stop', () => {
    vi.useFakeTimers()
    const fn = vi.fn()
    const debounced = $util.debounce(fn, 100)
    debounced(1); debounced(2); debounced(3)
    vi.advanceTimersByTime(99)
    expect(fn).not.toHaveBeenCalled()
    vi.advanceTimersByTime(1)
    expect(fn).toHaveBeenCalledOnce()
    expect(fn).toHaveBeenCalledWith(3)
    vi.useRealTimers()
  })
})

describe('$util.path', () => {
  it("puts the locale, then the gem's mount path (the vs-mount meta tag) before a path", () => {
    const { $util } = createGlobals()
    document.head.innerHTML = ''
    expect($util.path('/helps/0/fetch', 'en')).toBe('/en/helps/0/fetch')
    document.head.innerHTML = '<meta name="vs-mount" content="/admin">'
    expect($util.path('/helps/0/fetch', 'en')).toBe('/en/admin/helps/0/fetch')
    expect($util.path('/helps/1/fetch')).toBe('/admin/helps/1/fetch')
  })
})

describe('$util.set_site_icon', () => {
  it("points the layout's icon links at the new icon, dropping their fixed size", () => {
    document.head.innerHTML = '<link rel="icon" sizes="256x256" href="/old.png"><link rel="apple-touch-icon" href="/old.png">'
    const { $util } = createGlobals()
    $util.set_site_icon('/images/new.svg')
    const links = [ ...document.head.querySelectorAll('link') ]
    expect(links.map((l) => [ l.rel, l.getAttribute('href'), l.getAttribute('sizes') ])).toEqual([ [ 'icon', '/images/new.svg', null ], [ 'apple-touch-icon', '/images/new.svg', null ] ])
  })

  it('adds the links when the layout has none', () => {
    document.head.innerHTML = ''
    const { $util } = createGlobals()
    $util.set_site_icon('https://cdn.example.org/i.png')
    expect([ ...document.head.querySelectorAll('link') ].map((l) => [ l.rel, l.href ])).toEqual([ [ 'icon', 'https://cdn.example.org/i.png' ], [ 'apple-touch-icon', 'https://cdn.example.org/i.png' ] ])
  })
})
