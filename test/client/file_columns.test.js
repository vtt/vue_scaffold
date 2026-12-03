// File columns: the input shows the file a record has (a download link, an
// image small), checks a chosen file before it goes (size, kind) and sends
// it in base64; the list cell links to the download.
import { describe, it, expect } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import { createGlobals } from '../../frontend/globals'
import { formatSize, accepted, readFile, imageOptions, NO_IMAGE } from '../../frontend/files'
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

describe('VsOutputFile as a picture (options.image)', () => {
  const photo = { filename: 'me.jpg', content_type: 'image/jpeg', size: 9000, url: '/en/users/1/attachment?column=picture' }
  const cell = (value, image = { width: 40, height: 30 }) => mount(VsOutputFile, { props: { data: { value }, options: { image } }, global })
  const size = (img) => [ img.element.style.width, img.element.style.height ]
  const load = async (img, width, height) => {
    Object.defineProperty(img.element, 'naturalWidth', { value: width, configurable: true })
    Object.defineProperty(img.element, 'naturalHeight', { value: height, configurable: true })
    await img.trigger('load')
  }

  it('reads the option: true, a number, width and height', () => {
    expect(imageOptions({ image: true })).toEqual({ width: 48, height: 48, placeholder: null })
    expect(imageOptions({ image: 64 })).toEqual({ width: 64, height: 64, placeholder: null })
    expect(imageOptions({ image: { width: 80 } })).toEqual({ width: 80, height: 80, placeholder: null })
    expect(imageOptions({})).toBe(null)
  })

  it('shows the picture inline, no name or size; a larger one scaled down to fit, never cropped', async () => {
    const w = cell(photo)
    const img = w.find('img')
    expect(img.attributes('src')).toBe(photo.url + '&inline=1')
    expect([ img.attributes('alt'), w.find('a').exists(), w.text() ]).toEqual([ 'me.jpg', false, '' ])
    expect(size(img)).toEqual([ '40px', '30px' ]) // the largest, until it loads
    await load(img, 400, 300)
    expect(size(img)).toEqual([ '40px', '30px' ]) // 4:3 into 40 x 30
    const tall = cell(photo).find('img')
    await load(tall, 100, 300)
    expect(size(tall)).toEqual([ '10px', '30px' ]) // its height the limit: proportions kept
    expect(img.classes()).not.toContain('vs-no-image')
  })

  it('a smaller picture keeps its own size', async () => {
    const img = cell(photo).find('img')
    await load(img, 20, 25)
    expect(size(img)).toEqual([ '20px', '25px' ])
  })

  it('"no image" without a file, or when it does not load; or the placeholder given', async () => {
    expect(cell(null).find('img').attributes('src')).toBe(NO_IMAGE)
    expect(cell(null).find('img').attributes('alt')).toBe('No image')
    const w = cell(photo)
    await w.find('img').trigger('error')
    expect(w.find('img').attributes('src')).toBe(NO_IMAGE)
    expect(w.find('img').classes()).toContain('vs-no-image')
    expect(cell(null, { width: 40, placeholder: '/nobody.png' }).find('img').attributes('src')).toBe('/nobody.png')
  })
})
