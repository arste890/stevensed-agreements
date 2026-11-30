<template>
  <template
    v-for="(step, stepIndex) in steps"
    :key="step[0].uuid"
  >
    <template
      v-for="(field, fieldIndex) in step"
      :key="field.uuid"
    >
      <template
        v-for="(area, areaIndex) in field.areas"
        :key="areaIndex"
      >
        <template
          v-for="(pageElem, index) in [findPageElementForArea(area)]"
          :key="index"
        >
          <Teleport
            v-if="pageElem"
            :to="pageElem"
          >
            <FieldArea
              :ref="setAreaRef"
              v-model="values[field.uuid]"
              :values="values"
              :field="field"
              :area="area"
              :submittable="submittable"
              :page-width="1400"
              :page-height="(1400.0 / pageElem.offsetWidth) * pageElem.offsetHeight"
              :field-index="fieldIndex"
              :is-inline-size="isInlineSize"
              :scroll-padding="scrollPadding"
              :submitter="submitter"
              :with-field-placeholder="withFieldPlaceholder"
              :with-signature-id="withSignatureId"
              :is-active="currentStep === step"
              :with-label="withLabel && !withFieldPlaceholder && step.length < 2"
              :is-value-set="step.some((f) => f.uuid in values)"
              :attachments-index="attachmentsIndex"
              @click="[$emit('focus-step', stepIndex), maybeScrollOnClick(field, area)]"
            />
          </Teleport>
        </template>
      </template>
    </template>
  </template>
</template>

<script>
import FieldArea from './area'

export default {
  name: 'FieldAreas',
  components: {
    FieldArea
  },
  props: {
    steps: {
      type: Array,
      required: false,
      default: () => []
    },
    withSignatureId: {
      type: Boolean,
      required: false,
      default: false
    },
    submittable: {
      type: Boolean,
      required: false,
      default: true
    },
    submitter: {
      type: Object,
      required: true
    },
    values: {
      type: Object,
      required: false,
      default: () => ({})
    },
    withFieldPlaceholder: {
      type: Boolean,
      required: false,
      default: false
    },
    scrollPadding: {
      type: String,
      required: false,
      default: '-80px'
    },
    attachmentsIndex: {
      type: Object,
      required: false,
      default: () => ({})
    },
    withLabel: {
      type: Boolean,
      required: false,
      default: true
    },
    scrollEl: {
      type: Object,
      required: false,
      default: null
    },
    currentStep: {
      type: Array,
      required: false,
      default: () => []
    }
  },
  emits: ['focus-step'],
  data () {
    return {
      areaRefs: []
    }
  },
  computed: {
    isInlineSize () {
      return CSS.supports('container-type: size')
    },
    isMobileContainer () {
      const root = this.$root.$el.parentNode.getRootNode()
      const container = root.body || root.querySelector('div')

      return container.style.overflow === 'hidden'
    }
  },
  beforeUpdate () {
    this.areaRefs = []
  },
  methods: {
    findPageElementForArea (area) {
      return (this.$root.$el?.parentNode?.getRootNode() || document).getElementById(`page-${area.attachment_uuid}-${area.page}`)
    },
    scrollIntoField (field) {
      if (field?.areas) {
        this.scrollIntoArea(field.areas[0])
      }
    },
    maybeScrollOnClick (field, area) {
      if (['text', 'number', 'cells'].includes(field.type) && this.isMobileContainer) {
        this.scrollIntoArea(area)
      }
    },
    scrollIntoArea (area) {
      const areaRef = this.areaRefs.find((a) => a.area === area)

      if (areaRef) {
        // StevensED: below the sticky institutional header, the field (with its label tag above it) lands clear of
        // the header: its height plus room for the tag and spacing.
        const stickyHeader = !this.isMobileContainer && (!this.scrollEl || this.scrollEl === document.documentElement) &&
          document.querySelector('.se-site-header--sticky, #signing_form_header')

        if (this.isMobileContainer) {
          this.scrollInContainer(areaRef.$el)
        } else if (stickyHeader) {
          const areaRect = areaRef.$el.getBoundingClientRect()
          const headerBottom = stickyHeader.getBoundingClientRect().height
          let delta = areaRect.top - (headerBottom + 56)

          // The docked field card covers the bottom of the screen: a field that would end under it is brought up
          // above it (the page keeps room below the document for the card, so the end of the page can always be
          // scrolled clear of it). On wide screens the card sits in a column beside the page and covers nothing.
          const card = document.getElementById('form_container')
          const cardRect = card?.offsetHeight ? card.getBoundingClientRect() : null
          const pageRect = areaRef.$el.closest('page-container')?.getBoundingClientRect() || areaRect

          if (cardRect && cardRect.left < pageRect.right && cardRect.right > pageRect.left) {
            const room = card.getBoundingClientRect().top - 16

            if (areaRect.bottom - delta > room) delta = areaRect.bottom - room
          } else if (cardRect) {
            // With the card beside the page, the field sits a quarter of the way down the free screen, so the text
            // that leads up to it stays in view.
            delta = areaRect.top - (headerBottom + Math.max(56, Math.round((window.innerHeight - headerBottom) / 4)))
          }

          window.scrollTo({ top: Math.max(window.scrollY + delta, 0), behavior: 'smooth' })
        } else {
          const targetRect = areaRef.$refs.scrollToElem.getBoundingClientRect()
          const scrollEl = this.scrollEl || window

          let rootRect = {}

          if (this.scrollEl === document.documentElement) {
            rootRect = this.scrollEl.getBoundingClientRect()
          } else {
            const root = this.$root.$el?.parentNode?.classList?.contains('ds') ? this.$root.$el : document.body

            rootRect = root.getBoundingClientRect()
          }

          scrollEl.scrollTo({ top: targetRect.top - rootRect.top, behavior: 'smooth' })
        }

        return true
      }
    },
    scrollInContainer (target) {
      const root = this.$root.$el.parentNode.getRootNode()

      const scrollbox = root.getElementById('scrollbox')
      const formContainer = root.getElementById('form_container')

      // StevensED: with the sticky institutional header above the scroll area, place the field between the header
      // (with room for its label tag) and the docked field card, measured on screen.
      const stickyHeader = root.querySelector?.('.se-site-header--sticky, #signing_form_header')

      if (stickyHeader && formContainer && formContainer.offsetHeight) {
        const targetRect = target.getBoundingClientRect()
        const top = stickyHeader.getBoundingClientRect().bottom + 56
        const bottom = formContainer.getBoundingClientRect().top - 16
        let delta = targetRect.bottom - bottom

        if (targetRect.top - delta < top) delta = targetRect.top - top

        const scroller = scrollbox.scrollHeight > scrollbox.clientHeight ? scrollbox : scrollbox.parentNode

        scroller.scrollBy({ top: delta, behavior: 'smooth' })

        return
      }

      const container = root.body || root.querySelector('div')

      const isAndroid = /android/i.test(navigator.userAgent)
      const padding = isAndroid ? 128 : 64
      const scrollboxTop = isAndroid ? scrollbox.getBoundingClientRect().top : 0
      const boxRect = scrollbox.children[0].getBoundingClientRect()
      const targetRect = target.getBoundingClientRect()

      const targetTopRelativeToBox = targetRect.top - boxRect.top

      scrollbox.scrollTo({ top: targetTopRelativeToBox + scrollboxTop - container.offsetHeight + formContainer.offsetHeight + target.offsetHeight + padding, behavior: 'smooth' })
    },
    setAreaRef (el) {
      if (el) {
        this.areaRefs.push(el)
      }
    }
  }
}
</script>
