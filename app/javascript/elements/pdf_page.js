// StevensED: <pdf-page> draws one page of the real PDF with pdf.js over its page image.
//
//   <pdf-page data-pdf-url="/stevensed/document_pdf/…" data-page="0" data-sha256="…">
//     <img src="page image" …>
//   </pdf-page>
//
// - The image stays in place: it holds the layout (the field overlay is positioned against the
//   page container, so it stays exactly where it was), it is shown at once while pdf.js loads, and
//   it remains the page whenever pdf.js cannot draw (old browser, error, hash mismatch, a page whose
//   shape differs from the image).
// - Pages draw when they come near the viewport and are released when far away (phone memory).
// - The canvas is redrawn for the current device pixel ratio and pinch zoom, so text stays sharp.
// - A text layer carries the words for screen readers. The page is read-only: its text cannot be
//   selected, copied, cut or dragged out, and there is no context menu on it.
// - Print uses the page images (about 330 dpi), which are loaded eagerly before printing.

import { getPdfDocument, loadPdfjs } from '../lib/stevensed_pdf'

const MAX_CANVAS_PIXELS = 16 * 1024 * 1024 // iOS Safari's per-canvas limit
const MAX_OUTPUT_SCALE = 6
const ASPECT_TOLERANCE = 0.02
const REDRAW_THRESHOLD = 1.15

let nearObserver = null
let farObserver = null

function observers () {
  if (!nearObserver) {
    nearObserver = new IntersectionObserver((entries) => {
      entries.forEach((e) => e.isIntersecting && e.target.requestDraw())
    }, { rootMargin: '150% 0px' })

    farObserver = new IntersectionObserver((entries) => {
      entries.forEach((e) => !e.isIntersecting && e.target.release())
    }, { rootMargin: '600% 0px' })
  }

  return [nearObserver, farObserver]
}

function zoomFactor () {
  return (window.devicePixelRatio || 1) * (window.visualViewport?.scale || 1)
}

function isInsidePdfPage (node) {
  const el = node?.nodeType === Node.ELEMENT_NODE ? node : node?.parentElement

  return !!el?.closest?.('pdf-page')
}

let guardsInstalled = false

// Document-wide guards: a selection that reaches into a page cannot be copied or cut, and printing
// loads every page image first.
function installGuards () {
  if (guardsInstalled) return

  guardsInstalled = true

  const blockIfPage = (e) => {
    const selection = window.getSelection?.()

    const touchesPage = isInsidePdfPage(e.target) || (selection && selection.rangeCount > 0 &&
      [...Array(selection.rangeCount).keys()].some((i) => {
        const range = selection.getRangeAt(i)

        return isInsidePdfPage(range.commonAncestorContainer) ||
          [...document.querySelectorAll('pdf-page')].some((page) => range.intersectsNode(page))
      }))

    if (touchesPage) {
      e.preventDefault()
      e.clipboardData?.setData('text/plain', '')
    }
  }

  document.addEventListener('copy', blockIfPage, true)
  document.addEventListener('cut', blockIfPage, true)

  // Printing uses the page images. Ctrl/Cmd+P loads every one before the print dialog opens; a print
  // started from the browser menu loads them in beforeprint (most browsers print what has arrived).
  window.addEventListener('beforeprint', () => { preparePrint() })

  document.addEventListener('keydown', (e) => {
    // The signing page prints only its keep-a-copy notice (.se-print-notice): nothing to load first.
    if (document.querySelector('.se-print-notice')) return

    if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && e.key?.toLowerCase() === 'p' && document.querySelector('pdf-page')) {
      e.preventDefault()

      preparePrint().finally(() => window.print())
    }
  }, true)
}

const PRINT_IMAGE_TIMEOUT = 15000
const IMAGE_FIRST_TIMEOUT = 2000

function imageReady (img) {
  if (!img || (img.complete && img.naturalWidth)) return Promise.resolve()

  return new Promise((resolve) => {
    img.addEventListener('load', resolve, { once: true })
    img.addEventListener('error', resolve, { once: true })
    setTimeout(resolve, IMAGE_FIRST_TIMEOUT)
  })
}

export function preparePrint () {
  if (document.querySelector('.se-print-notice')) return Promise.resolve()

  const images = [...document.querySelectorAll('pdf-page > img')]

  images.forEach((img) => { img.loading = 'eager' })

  const loaded = Promise.all(images.map((img) => (img.complete && img.naturalWidth) ? null : img.decode().catch(() => null)))

  return Promise.race([loaded, new Promise((resolve) => setTimeout(resolve, PRINT_IMAGE_TIMEOUT))])
}

window.StevensedPdfPages = { preparePrint }

export default class PdfPage extends HTMLElement {
  static get observedAttributes () {
    return ['data-pdf-url', 'data-page']
  }

  // The builder reuses elements when documents are replaced or pages move.
  attributeChangedCallback (_name, oldValue, newValue) {
    if (oldValue === newValue || !this.image) return

    this.failed = false
    this.release()

    if (this.pdfUrl && this.getBoundingClientRect().top < window.innerHeight * 2.5) this.requestDraw()
  }

  connectedCallback () {
    this.image = this.querySelector('img')

    if (!this.image) return

    installGuards()

    this.classList.add('stevensed-pdf-page')
    this.setAttribute('role', 'group')

    if (this.image.alt) this.setAttribute('aria-label', this.image.alt)

    this.image.setAttribute('draggable', 'false')

    this.blockEvent = (e) => e.preventDefault()

    ;['contextmenu', 'dragstart', 'selectstart', 'copy', 'cut'].forEach((name) => {
      this.addEventListener(name, this.blockEvent)
    })

    if (!this.pdfUrl || !window.IntersectionObserver || !window.ResizeObserver) return

    // The page image comes first: pdf.js and the PDF (about 800 KB together) start downloading once
    // it has arrived, or after IMAGE_FIRST_TIMEOUT, so they never slow the first page on a slow
    // network. A document's first page then fetches the PDF straight away.
    this.imageReady = imageReady(this.image)

    this.imageReady.then(() => {
      if (!this.isConnected) return

      if (this.pageNumber === 1) {
        getPdfDocument(this.pdfUrl, this.dataset.sha256).catch(() => {})
      } else {
        loadPdfjs().catch(() => {})
      }
    })

    const [near, far] = observers()

    near.observe(this)
    far.observe(this)

    this.resizeObserver = new ResizeObserver(() => this.onResize())
    this.resizeObserver.observe(this)

    this.onZoom = () => this.scheduleRedraw()

    window.visualViewport?.addEventListener('resize', this.onZoom)
    this.watchPixelRatio()
  }

  disconnectedCallback () {
    nearObserver?.unobserve(this)
    farObserver?.unobserve(this)
    this.resizeObserver?.disconnect()
    window.visualViewport?.removeEventListener('resize', this.onZoom)
    this.pixelRatioQuery?.removeEventListener('change', this.onPixelRatioChange)
    this.release()
  }

  get pdfUrl () {
    return this.dataset.pdfUrl
  }

  get pageNumber () {
    return parseInt(this.dataset.page || '0', 10) + 1
  }

  watchPixelRatio () {
    this.pixelRatioQuery?.removeEventListener('change', this.onPixelRatioChange)

    this.pixelRatioQuery = window.matchMedia?.(`(resolution: ${window.devicePixelRatio || 1}dppx)`)
    this.onPixelRatioChange = () => {
      this.watchPixelRatio()
      this.scheduleRedraw()
    }

    this.pixelRatioQuery?.addEventListener?.('change', this.onPixelRatioChange)
  }

  onResize () {
    if (this.textLayer && this.pageWidth) {
      this.textLayer.style.setProperty('--total-scale-factor', this.clientWidth / this.pageWidth)
    }

    this.scheduleRedraw()
  }

  scheduleRedraw () {
    if (!this.canvas) return

    clearTimeout(this.redrawTimer)

    this.redrawTimer = setTimeout(() => {
      const wanted = this.targetCanvasWidth()

      if (wanted && (wanted / this.canvas.width > REDRAW_THRESHOLD || this.canvas.width / wanted > REDRAW_THRESHOLD * 2)) {
        this.requestDraw(true)
      }
    }, 250)
  }

  targetCanvasWidth () {
    const cssWidth = this.clientWidth

    if (!cssWidth || !this.pageWidth) return 0

    const aspect = this.pageHeight / this.pageWidth
    const byScale = cssWidth * Math.min(zoomFactor(), MAX_OUTPUT_SCALE)
    const byPixels = Math.sqrt(MAX_CANVAS_PIXELS / aspect)

    return Math.floor(Math.min(byScale, byPixels))
  }

  requestDraw (force = false) {
    if (this.failed || (!force && (this.canvas || this.drawing))) return

    this.drawing = this.draw().catch((error) => {
      if (error?.name === 'RenderingCancelledException') return

      this.failed = true
      this.showImage()

      console.warn('[pdf-page] keeping the page image:', error?.message || error)
    }).finally(() => { this.drawing = null })
  }

  async draw () {
    const token = (this.drawToken = (this.drawToken || 0) + 1)

    await this.imageReady

    const [lib, pdf] = await Promise.all([loadPdfjs(), getPdfDocument(this.pdfUrl, this.dataset.sha256)])

    if (token !== this.drawToken || !this.isConnected) return

    this.page ||= await pdf.getPage(this.pageNumber)

    const base = this.page.getViewport({ scale: 1 })

    this.pageWidth = base.width
    this.pageHeight = base.height

    // The field overlay is laid out against the page image; never draw a page of another shape.
    const boxAspect = this.clientHeight / this.clientWidth
    const pageAspect = base.height / base.width

    if (this.clientWidth && Math.abs(boxAspect - pageAspect) / pageAspect > ASPECT_TOLERANCE) {
      throw new Error(`page ${this.pageNumber} shape differs from its image`)
    }

    const width = this.targetCanvasWidth()

    if (!width) return

    const viewport = this.page.getViewport({ scale: width / base.width })
    const canvas = document.createElement('canvas')

    canvas.width = Math.floor(viewport.width)
    canvas.height = Math.floor(viewport.height)
    canvas.className = 'stevensed-pdf-page__canvas'
    canvas.setAttribute('aria-hidden', 'true')

    this.renderTask?.cancel()
    this.renderTask = this.page.render({
      canvas,
      viewport,
      annotationMode: lib.AnnotationMode.ENABLE
    })

    await this.renderTask.promise

    if (token !== this.drawToken || !this.isConnected) {
      canvas.width = canvas.height = 0

      return
    }

    if (this.canvas) {
      this.canvas.replaceWith(canvas)
      this.canvas.width = this.canvas.height = 0
    } else {
      this.prepend(canvas)
    }

    this.canvas = canvas

    if (!this.textLayer) await this.drawTextLayer(lib, base)

    this.classList.add('stevensed-pdf-page--drawn')
  }

  async drawTextLayer (lib, base) {
    const container = document.createElement('div')

    container.className = 'textLayer stevensed-pdf-page__text'
    container.style.setProperty('--total-scale-factor', this.clientWidth / base.width)
    container.style.setProperty('--scale-round-x', '1px')
    container.style.setProperty('--scale-round-y', '1px')

    const layer = new lib.TextLayer({
      textContentSource: this.page.streamTextContent(),
      container,
      viewport: this.page.getViewport({ scale: this.clientWidth / base.width })
    })

    await layer.render()

    // Words for assistive technology only: never focusable, editable or selectable.
    container.querySelectorAll('[contenteditable]').forEach((el) => el.removeAttribute('contenteditable'))

    this.canvas.after(container)
    this.textLayer = container
  }

  showImage () {
    this.classList.remove('stevensed-pdf-page--drawn')
  }

  release () {
    this.drawToken = (this.drawToken || 0) + 1
    this.renderTask?.cancel()
    this.renderTask = null
    clearTimeout(this.redrawTimer)

    this.showImage()

    if (this.canvas) {
      this.canvas.width = this.canvas.height = 0
      this.canvas.remove()
      this.canvas = null
    }

    this.textLayer?.remove()
    this.textLayer = null
    this.page?.cleanup()
    this.page = null
  }
}
