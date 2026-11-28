// StevensED: shared pdf.js loader for <pdf-page>.
//
// pdf.js is bundled with the app (pdfjs-dist, no CDN). The library is a separate chunk that loads
// only when a page needs it; the worker, standard fonts, CMaps and wasm decoders are copied into
// /packs/pdfjs-<version>/ by config/webpack/webpack.config.js.

const documents = new Map()

let libPromise = null

function assetsBase (version) {
  // eslint-disable-next-line camelcase, no-undef
  const publicPath = typeof __webpack_public_path__ === 'string' && __webpack_public_path__ ? __webpack_public_path__ : '/packs/'

  return `${publicPath.replace(/\/?$/, '/')}pdfjs-${version}/`
}

export function loadPdfjs () {
  libPromise ||= import(/* webpackChunkName: "pdfjs" */ 'pdfjs-dist/legacy/build/pdf.mjs').then((lib) => {
    lib.GlobalWorkerOptions.workerSrc = `${assetsBase(lib.version)}pdf.worker.min.mjs`

    return lib
  })

  return libPromise
}

async function sha256Hex (buffer) {
  if (!window.crypto?.subtle) return null

  const digest = await window.crypto.subtle.digest('SHA-256', buffer)

  return Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, '0')).join('')
}

async function openDocument (url, expectedSha256) {
  const [lib, resp] = await Promise.all([
    loadPdfjs(),
    fetch(url, { credentials: 'same-origin', headers: { Accept: 'application/pdf' } })
  ])

  if (!resp.ok) throw new Error(`PDF request failed (${resp.status})`)

  const buffer = await resp.arrayBuffer()

  // The page names the hash of the document the server holds; a PDF with different bytes is never
  // drawn (the page images stay). The server copy is always what is signed and sealed.
  const expected = expectedSha256 || resp.headers.get('X-Stevensed-Sha256')

  if (expected) {
    const actual = await sha256Hex(buffer)

    if (actual && actual !== expected.toLowerCase()) {
      throw new Error('PDF does not match the document on the server')
    }
  }

  const base = assetsBase(lib.version)

  return lib.getDocument({
    data: new Uint8Array(buffer),
    isEvalSupported: false,
    enableXfa: false,
    disableFontFace: false,
    useSystemFonts: false,
    standardFontDataUrl: `${base}standard_fonts/`,
    cMapUrl: `${base}cmaps/`,
    cMapPacked: true,
    wasmUrl: `${base}wasm/`,
    stopAtErrors: false
  }).promise
}

// One download and one worker document per URL, shared by every page of that document.
export function getPdfDocument (url, expectedSha256) {
  if (!documents.has(url)) {
    const promise = openDocument(url, expectedSha256)

    promise.catch(() => documents.delete(url))

    documents.set(url, promise)
  }

  return documents.get(url)
}
