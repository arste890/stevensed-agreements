export default class extends HTMLElement {
  connectedCallback () {
    this.selector = document.getElementById(this.dataset.selectorId)

    this.addEventListener('click', () => this.scroll())

    // StevensED: page thumbnails are focusable; Enter and Space move to the page as a click does.
    this.addEventListener('keydown', (event) => {
      if (event.key === 'Enter' || event.key === ' ') {
        event.preventDefault()
        this.scroll()
      }
    })
  }

  scroll () {
    this.selector = this.selector || document.getElementById(this.dataset.selectorId)
    this.selector?.scrollIntoView({ behavior: 'smooth', block: 'start' })
    history.replaceState(null, null, `#${this.dataset.selectorId}`)
  }
}
