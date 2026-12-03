// File columns: the input shows the file a record has (a download link, an
// image small), checks a chosen file before it goes (size, kind) and sends
// it in base64; the list cell links to the download.
import { describe, it, expect } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import { createGlobals } from '../../frontend/globals'
import { formatSize, accepted, readFile } from '../../frontend/files'
import VsInputFile from '../../frontend/components/inputs/VsInputFile.vue'
import VsOutputFile from '../../frontend/components/outputs/VsOutputFile.vue'

const { $util, $i18n } = createGlobals()
const global = { config: { globalProperties: { $util, $i18n } } }
const saved = { filename: 'terms.pdf', content_type: 'application/pdf', size: 2048, url: '/en/gadgets/1/attachment?column=contract' }
const field = (props) => mount(VsInputFile, { props: { label: 'Contract', column: 'contract', options: {}, ...props }, global })

// choosing a file in the (hidden) file input
async function choose(w, file) {
  const input = w.find('input[type="file"]')
  Object.defineProperty(input.element, 'files', { value: [ file ], configurable: true })
  await input.trigger('change')
  await new Promise((resolve) => setTimeout(resolve, 20)) // FileReader
  await flushPromises()
}

describe('files.js', () => {
  it('sizes for reading', () => {
    expect([ formatSize(12), formatSize(2048), formatSize(1536000), formatSize(null) ]).toEqual([ '12 bytes', '2.0 KB', '1.5 MB', '' ])
  })

  it('accept like the file input: extensions, types, families', () => {
    const pdf = { name: 'Terms.PDF', type: 'application/pdf' }
    expect(accepted('.pdf,image/*', pdf)).toBe(true)
    expect(accepted('image/*', { name: 'a.png', type: 'image/png' })).toBe(true)
    expect(accepted('image/*', pdf)).toBe(false)
    expect(accepted('', pdf)).toBe(true)
  })

  it('reads a file as the form sends it', async () => {
    const upload = await readFile(new File([ 'hello' ], 'hi.txt', { type: 'text/plain' }))
    expect(upload).toEqual({ filename: 'hi.txt', content_type: 'text/plain', size: 5, data: btoa('hello') })
  })
})

describe('VsInputFile', () => {
  it('shows the saved file as a download link with its size', () => {
    const w = field({ value: saved })
    const a = w.find('.vs-input-file-current a')
    expect([ a.attributes('href'), a.text() ]).toEqual([ saved.url, 'terms.pdf' ])
    expect(w.text()).toContain('2.0 KB')
  })

  it('sends a chosen file in base64, and null to remove it', async () => {
    const w = field({ value: saved })
    await choose(w, new File([ 'abc' ], 'new.pdf', { type: 'application/pdf' }))
    expect(w.emitted('input').at(-1)).toEqual([ { filename: 'new.pdf', content_type: 'application/pdf', size: 3, data: btoa('abc') } ])
    await w.setProps({ value: w.emitted('input').at(-1)[0] })
    expect(w.text()).toContain('To be saved')
    await w.findAll('.vs-input-file-buttons button').at(1).trigger('click')
    expect(w.emitted('input').at(-1)).toEqual([ null ])
    await w.setProps({ value: null })
    expect(w.text()).toContain('To be removed when saved')
  })

  it('refuses a file too large or of a kind it does not take, before sending it', async () => {
    const w = field({ value: null, options: { max_size: 2, accept: 'image/*' } })
    await choose(w, new File([ 'abc' ], 'big.png', { type: 'image/png' }))
    expect(w.text()).toContain('The file is too large (at most 2 bytes)')
    expect(w.emitted('validation').at(-1)).toEqual([ false ])
    await choose(w, new File([ 'a' ], 'a.pdf', { type: 'application/pdf' }))
    expect(w.text()).toContain('Not a file of the kind it takes (image/*)')
    expect(w.emitted('input')).toBeUndefined()
  })

  it('required: invalid without a file, and no remove button', () => {
    const w = field({ value: null, options: { required: true } })
    expect(w.emitted('validation').at(-1)).toEqual([ false ])
    expect(w.findAll('.vs-input-file-buttons button').length).toBe(1)
  })

  it('an image is shown small: the saved one inline, a chosen one from its data', () => {
    expect(field({ value: { ...saved, content_type: 'image/png' } }).find('img').attributes('src')).toBe(saved.url + '&inline=1')
    expect(field({ value: { filename: 'a.png', content_type: 'image/png', size: 1, data: 'QQ==' } }).find('img').attributes('src')).toBe('data:image/png;base64,QQ==')
    expect(field({ value: saved }).find('img').exists()).toBe(false)
  })

  it('read-only (Properties): the link, no buttons', () => {
    const w = field({ value: saved, options: { readonly: true } })
    expect(w.find('a').exists()).toBe(true)
    expect(w.find('button').exists()).toBe(false)
  })
})

describe('VsOutputFile', () => {
  const cell = (value) => mount(VsOutputFile, { props: { data: { value }, options: {} }, global })

  it('links the file name to its download, with its size; nothing without a file', () => {
    const w = cell(saved)
    expect([ w.find('a').attributes('href'), w.find('a').text(), w.find('.vs-output-file-size').text() ]).toEqual([ saved.url, 'terms.pdf', '2.0 KB' ])
    expect(cell({ filename: 'gone.pdf', size: 1 }).find('a').exists()).toBe(false) // the recycle bin: no download
    expect(cell(null).text()).toBe('')
  })
})
