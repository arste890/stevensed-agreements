// StevensED: printing a document page by page.
//
// Printing builds #se-print-root: one sheet per document page, at the page's own size and orientation (a named
// @page rule per size, margin 0), the page drawn by pdf.js at print resolution, and a copy of the page's field
// overlay (values and signatures, laid out in container units) on top. Everything else on the screen is left out
// (stevensed_pdf_page.scss, body.se-print-ready).
//
// - The Print button and Ctrl/Cmd+P wait for every page to be drawn ("Preparing to print"), then print.
// - A print started another way (browser menu, iOS share sheet) cannot be made to wait: beforeprint builds the
//   sheets at once from what is already there (drawn canvases, otherwise the page images).

import { getPdfDocument } from './stevensed_pdf'

const ROOT_ID = 'se-print-root'
const STYLE_ID = 'se-print-pages'
const MAX_PIXELS = 16 * 1024 * 1024
const POINTS_PER_INCH = 72

let preparing = null
let objectUrls = []

function printDpi () {
  return window.matchMedia?.('(pointer: coarse)').matches ? 200 : 300
}

function pageContainers () {
  return [...document.querySelectorAll('page-container')].filter((pc) => pc.querySelector(':scope > pdf-page'))
}

function overlayOf (pageContainer) {
  return [...pageContainer.children].find((el) => el.tagName === 'DIV')
}

function imageSize (img) {
  const w = parseFloat(img.getAttribute('width')) || img.naturalWidth || 1400
  const h = parseFloat(img.getAttribute('height')) || img.naturalHeight || 1812

  // Without the PDF at hand, a page image is taken as 8.5 inches wide.
  return [8.5 * POINTS_PER_INCH, (8.5 * POINTS_PER_INCH * h) / w]
}

function canvasToUrl (canvas) {
  return new Promise((resolve) => {
    canvas.toBlob((blob) => {
      canvas.width = canvas.height = 0

      if (!blob) return resolve(null)

      const url = URL.createObjectURL(blob)

      objectUrls.push(url)
      resolve(url)
    }, 'image/png')
  })
}

async function renderPage (pdfPage) {
  const base = pdfPage.getViewport({ scale: 1 })
  let scale = printDpi() / POINTS_PER_INCH

  if (base.width * base.height * scale * scale > MAX_PIXELS) {
    scale = Math.sqrt(MAX_PIXELS / (base.width * base.height))
  }

  const viewport = pdfPage.getViewport({ scale })
  const canvas = document.createElement('canvas')

  canvas.width = Math.floor(viewport.width)
  canvas.height = Math.floor(viewport.height)

  await pdfPage.render({ canvas, viewport }).promise

  return canvasToUrl(canvas)
}

// Chromium lays every printed page out at the first page's width and shrinks anything wider, so a landscape page
// is laid out in portrait with its content turned a quarter clockwise, and `page-orientation: rotate-left` turns
// the sheet back: the printout has the page at its own size and orientation. Safari and Firefox take the
// landscape size as it is.
const ROTATE_LANDSCAPE = !!(window.chrome || navigator.userAgentData?.brands?.some((b) => /Chrom/.test(b.brand)))

function isRotated (widthPt, heightPt) {
  return ROTATE_LANDSCAPE && widthPt > heightPt
}

// One sheet: the drawn page (or its image) and a copy of the page's overlay.
function buildSheet (pageContainer, src, widthPt, heightPt, pageName) {
  const sheet = document.createElement('div')
  const rotated = isRotated(widthPt, heightPt)

  sheet.className = 'se-print-sheet'
  sheet.style.page = pageName

  const face = document.createElement('div')

  face.className = 'se-print-face'

  if (rotated) {
    sheet.style.width = `${heightPt}pt`
    sheet.style.height = `${widthPt}pt`
    face.style.width = `${widthPt}pt`
    face.style.height = `${heightPt}pt`
    face.style.transform = `translateX(${heightPt}pt) rotate(90deg)`
  } else if (ROTATE_LANDSCAPE) {
    // Chromium honours `margin: 0`, so the sheet is the page's own size (vh units blank its printout).
    sheet.style.width = `${widthPt}pt`
    sheet.style.height = `${heightPt}pt`
    face.style.width = '100%'
    face.style.height = '100%'
  } else {
    // The page's own size, or smaller to fit when the browser keeps its own margins (iOS and macOS Safari add a
    // header and footer); the shape never changes, so the fields stay in place.
    // A few px short of the page: a sheet that fills the page exactly makes Firefox add a blank page after it.
    sheet.style.width = `min(${widthPt}pt, 100vw, calc((100vh - 4px) * ${widthPt / heightPt}))`
    sheet.style.aspectRatio = `${widthPt} / ${heightPt}`
    face.style.width = '100%'
    face.style.height = '100%'
  }

  const img = document.createElement('img')

  img.alt = ''
  img.src = src
  face.appendChild(img)

  const overlay = overlayOf(pageContainer)

  if (overlay) {
    const copy = overlay.cloneNode(true)

    copy.removeAttribute('id')
    copy.className = 'se-print-overlay'
    copy.querySelectorAll('[id]').forEach((el) => el.removeAttribute('id'))
    face.appendChild(copy)
  }

  sheet.appendChild(face)

  return sheet
}

function pageStyles (sizes) {
  return [...sizes.entries()].map(([key, name]) => {
    const [w, h] = key.split('x').map(parseFloat)

    return isRotated(w, h)
      ? `@page ${name} { size: ${h}pt ${w}pt; margin: 0; page-orientation: rotate-left; }`
      : `@page ${name} { size: ${w}pt ${h}pt; margin: 0; }`
  }).join('\n')
}

function install (sheets, sizes) {
  cleanup()

  const root = document.createElement('div')

  root.id = ROOT_ID
  root.setAttribute('aria-hidden', 'true')
  sheets.forEach((sheet) => root.appendChild(sheet))

  const style = document.createElement('style')

  style.id = STYLE_ID
  style.textContent = pageStyles(sizes)

  document.head.appendChild(style)
  document.body.appendChild(root)
  document.body.classList.add('se-print-ready')

  // Firefox's print preview starts a blank page when the page type changes after the last sheet (from its
  // named size back to the document's default), so the document and the root take the last sheet's page type.
  const lastPage = sheets[sheets.length - 1]?.style.page || ''

  root.style.page = lastPage
  document.documentElement.style.setProperty('page', lastPage)
  document.body.style.setProperty('page', lastPage)
}

function sizeName (sizes, widthPt, heightPt) {
  const key = `${Math.round(widthPt * 100) / 100}x${Math.round(heightPt * 100) / 100}`

  if (!sizes.has(key)) sizes.set(key, `se-print-${sizes.size}`)

  return sizes.get(key)
}

// Every page drawn at print resolution. onProgress(done, total).
async function buildFull (onProgress) {
  const containers = pageContainers()
  const sizes = new Map()
  const sheets = []

  for (const [index, pc] of containers.entries()) {
    const pdfPageEl = pc.querySelector(':scope > pdf-page')
    const img = pdfPageEl.querySelector('img')
    let src = null
    let size = null

    if (pdfPageEl.dataset.pdfUrl) {
      try {
        const pdf = await getPdfDocument(pdfPageEl.dataset.pdfUrl, pdfPageEl.dataset.sha256)
        const page = await pdf.getPage(parseInt(pdfPageEl.dataset.page || '0', 10) + 1)
        const base = page.getViewport({ scale: 1 })

        size = [base.width, base.height]
        src = await renderPage(page)
      } catch (error) {
        console.warn('[print] using the page image:', error?.message || error)
      }
    }

    if (!src) {
      img.loading = 'eager'
      await img.decode().catch(() => {})
      src = img.currentSrc || img.src
      size = imageSize(img)
    }

    const sheet = buildSheet(pc, src, size[0], size[1], sizeName(sizes, size[0], size[1]))

    // The print snapshot is taken at once: every sheet's image must be decoded before printing.
    await sheet.querySelector('img').decode().catch(() => {})

    sheets.push(sheet)
    onProgress?.(index + 1, containers.length)
  }

  install(sheets, sizes)
}

// At once, from what is on the page now: used when the print could not be prepared first.
function buildQuick () {
  const sizes = new Map()
  const sheets = pageContainers().map((pc) => {
    const pdfPageEl = pc.querySelector(':scope > pdf-page')
    const img = pdfPageEl.querySelector('img')
    const canvas = pdfPageEl.querySelector('canvas')
    const [widthPt, heightPt] = pdfPageEl.printSizePt ||
      (pdfPageEl.pageWidth ? [pdfPageEl.pageWidth, pdfPageEl.pageHeight] : imageSize(img))

    img.loading = 'eager'

    let src = img.currentSrc || img.src

    if (canvas && canvas.width) {
      try { src = canvas.toDataURL('image/png') } catch (e) {}
    }

    return buildSheet(pc, src, widthPt, heightPt, sizeName(sizes, widthPt, heightPt))
  })

  install(sheets, sizes)
}

function showProgress () {
  const el = document.createElement('div')

  el.className = 'se-print-progress'
  el.setAttribute('role', 'status')
  el.setAttribute('aria-live', 'polite')
  el.innerHTML = '<div class="se-print-progress__box">Preparing to print…</div>'
  document.body.appendChild(el)

  return {
    update (done, total) { el.firstChild.textContent = `Preparing to print: page ${done} of ${total}` },
    remove () { el.remove() }
  }
}

export function cleanup () {
  document.getElementById(ROOT_ID)?.remove()
  document.getElementById(STYLE_ID)?.remove()
  document.body.classList.remove('se-print-ready')
  document.documentElement.style.removeProperty('page')
  document.body.style.removeProperty('page')
  objectUrls.forEach((url) => URL.revokeObjectURL(url))
  objectUrls = []
}

// Draw every page, then open the print dialog.
export function printDocument () {
  if (preparing) return preparing

  const progress = showProgress()

  preparing = buildFull((done, total) => progress.update(done, total))
    .catch((error) => {
      console.warn('[print] preparing failed, printing what is on the page:', error?.message || error)
      buildQuick()
    })
    .then(() => {
      progress.remove()
      window.print()
    })
    .finally(() => { preparing = null })

  return preparing
}

// A print started from the browser menu or the iOS share sheet uses the page images of pages not drawn at that
// moment, so they are fetched in the background once the page is idle (low priority, one at a time).
function warmPageImages () {
  const images = [...document.querySelectorAll('pdf-page > img[loading="lazy"]')]
  const next = () => {
    const img = images.shift()

    if (!img) return

    img.fetchPriority = 'low'
    img.loading = 'eager'
    img.decode().catch(() => {}).finally(() => setTimeout(next, 50))
  }

  next()
}

// Every page's size in points, read from the PDF (cheap: no drawing), so a quick print has the right sheet sizes.
function learnPageSizes () {
  document.querySelectorAll('pdf-page[data-pdf-url]').forEach((el) => {
    getPdfDocument(el.dataset.pdfUrl, el.dataset.sha256)
      .then((pdf) => pdf.getPage(parseInt(el.dataset.page || '0', 10) + 1))
      .then((page) => {
        const { width, height } = page.getViewport({ scale: 1 })

        el.printSizePt = [width, height]
      })
      .catch(() => {})
  })
}

function whenIdle (fn) {
  const run = () => (window.requestIdleCallback ? window.requestIdleCallback(fn, { timeout: 5000 }) : setTimeout(fn, 1500))

  if (document.readyState === 'complete') run()
  else window.addEventListener('load', run, { once: true })
}

let installed = false

export function installPrintHandling () {
  if (installed) return

  installed = true

  whenIdle(() => {
    warmPageImages()
    learnPageSizes()
  })

  window.addEventListener('beforeprint', () => {
    if (!document.body.classList.contains('se-print-ready') && pageContainers().length) buildQuick()
  })

  window.addEventListener('afterprint', () => cleanup())

  document.addEventListener('keydown', (e) => {
    if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && e.key?.toLowerCase() === 'p' && pageContainers().length) {
      e.preventDefault()
      printDocument()
    }
  }, true)

  document.addEventListener('click', (e) => {
    const button = e.target.closest?.('[data-se-print]')

    if (button) {
      e.preventDefault()
      printDocument()
    }
  })
}

window.StevensedPrint = { printDocument, buildFull, buildQuick, cleanup }
