<template>
  <div
    id="form_completed"
    class="mx-auto max-w-md flex flex-col completed-form se-done"
    dir="auto"
    role="status"
    tabindex="-1"
  >
    <div class="flex items-center gap-2 mx-auto completed-form-heading se-done__title">
      <IconCircleCheck
        class="inline shrink-0 completed-form-icon"
        aria-hidden="true"
        :width="26"
        :height="26"
        :stroke-width="1.75"
      />
      <span class="font-semibold text-xl completed-form-message-title">
        {{ completedMessage.title || (awaitingOthers ? t('signed_by_you') : (hasSignatureFields ? (hasMultipleDocuments ? t('documents_have_been_signed') : t('document_has_been_signed')) : t('form_has_been_completed'))) }}
      </span>
    </div>
    <div
      v-if="completedMessage.body"
      class="mt-2 completed-form-message-body"
    >
      <MarkdownContent
        :string="completedMessage.body"
      />
    </div>
    <p
      v-else-if="awaitingOthers"
      class="mt-1 text-center completed-form-message-body se-done__lede"
    >
      {{ t('awaiting_other_signers') }}
    </p>
    <p
      v-else-if="withDownloadButton && (!isWebView || isNativeApp)"
      class="mt-1 text-center completed-form-message-body se-done__lede"
    >
      {{ t('your_copy_is_ready') }}
    </p>
    <!-- StevensED: the same ending as the standalone completed page: Download (primary), Email me a copy (secondary),
         then the signing date. -->
    <div class="space-y-3 mt-5 se-done__actions">
      <a
        v-if="completedButton.url"
        :href="sanitizeUrl(completedButton.url)"
        rel="noopener noreferrer nofollow"
        class="white-button flex items-center w-full completed-form-completed-button"
      >
        <span>
          {{ completedButton.title || 'Back to website' }}
        </span>
      </a>
      <div
        v-if="(!isWebView || isNativeApp) && withDownloadButton"
        class="flex flex-wrap w-full completed-form-download"
      >
        <button
          class="base-button flex items-center space-x-1 flex-1 completed-form-download-button"
          :class="{ '!rounded-r-none !pr-2': !isWebView }"
          :disabled="isDownloading"
          :aria-label="`${t('download')}: ${t(awaitingOthers ? 'download_kind_documents_partial' : 'download_kind_documents')}`"
          @click.prevent="download('documents')"
        >
          <IconInnerShadowTop
            v-if="isDownloading"
            class="animate-spin"
            aria-hidden="true"
          />
          <IconDownload
            v-else
            aria-hidden="true"
          />
          <span>
            {{ t('download') }}
          </span>
        </button>
        <button
          v-if="!isWebView"
          type="button"
          class="base-button !rounded-l-none !pl-1 !pr-2 !border-l-neutral-500 completed-form-download-menu-button"
          :aria-label="t('download_choices')"
          :aria-expanded="isDownloadMenuOpen ? 'true' : 'false'"
          :disabled="isDownloading"
          @click.prevent="isDownloadMenuOpen = !isDownloadMenuOpen"
        >
          <IconChevronDown aria-hidden="true" />
        </button>
        <ul
          v-if="isDownloadMenuOpen && !isWebView"
          class="basis-full w-full order-first mb-2 p-1 menu text-base bg-base-100 border border-base-300 rounded-box text-left completed-form-download-kinds"
        >
          <li
            v-for="kind in downloadKinds"
            :key="kind"
          >
            <button
              type="button"
              class="flex items-center space-x-2"
              @click.prevent="isDownloadMenuOpen = false; download(kind)"
            >
              <IconDownload
                class="w-5 h-5"
                aria-hidden="true"
              />
              <span class="whitespace-nowrap">{{ t(awaitingOthers && kind === 'documents' ? 'download_kind_documents_partial' : `download_kind_${kind}`) }}</span>
            </button>
          </li>
        </ul>
      </div>
      <button
        v-if="canSendEmail && !isDemo && withSendCopyButton"
        class="white-button !h-auto flex items-center space-x-1 w-full completed-form-send-copy-button"
        :disabled="isSendingCopy"
        @click.prevent="sendCopyToEmail"
      >
        <IconInnerShadowTop
          v-if="isSendingCopy"
          class="animate-spin"
          aria-hidden="true"
        />
        <IconMail
          v-else
          aria-hidden="true"
        />
        <span>
          {{ t('send_copy_via_email') }}
        </span>
      </button>
      <p
        class="text-sm text-center empty:hidden completed-form-notice"
        :class="{ 'text-error': isNoticeError }"
        aria-live="polite"
        aria-atomic="true"
      >{{ notice }}</p>
      <p
        v-if="!completedMessage.body"
        class="se-done__meta"
      >
        {{ t(hasSignatureFields ? 'signed_on_date' : 'completed_on_date').replace('{date}', signedOnDate) }}
      </p>
      <a
        v-if="isDemo"
        target="_blank"
        href="https://github.com/docusealco/docuseal"
        class="white-button flex items-center space-x-1 w-full"
      >
        <IconBrandGithub />
        <span>
          Star on Github
        </span>
      </a>
      <a
        v-if="isDemo"
        href="https://docuseal.com/sign_up"
        class="white-button flex items-center space-x-1 w-full"
      >
        <IconLogin />
        <span>
          {{ t('create_a_free_account') }}
        </span>
      </a>
    </div>
  </div>
</template>

<script>
import { IconCircleCheck, IconBrandGithub, IconMail, IconDownload, IconInnerShadowTop, IconLogin, IconChevronDown } from '@tabler/icons-vue'
import MarkdownContent from './markdown_content'
import { sanitizeUrl } from '@braintree/sanitize-url'

export default {
  name: 'FormCompleted',
  components: {
    MarkdownContent,
    IconCircleCheck,
    IconInnerShadowTop,
    IconBrandGithub,
    IconMail,
    IconLogin,
    IconDownload,
    IconChevronDown
  },
  inject: ['baseUrl', 't'],
  props: {
    // StevensED: other parties still have to sign, so the final copy is not ready yet.
    awaitingOthers: {
      type: Boolean,
      required: false,
      default: false
    },
    submitterSlug: {
      type: String,
      required: true
    },
    isDemo: {
      type: Boolean,
      required: false,
      default: false
    },
    attribution: {
      type: Boolean,
      required: false,
      default: true
    },
    hasSignatureFields: {
      type: Boolean,
      required: false,
      default: false
    },
    hasMultipleDocuments: {
      type: Boolean,
      required: false,
      default: false
    },
    withDownloadButton: {
      type: Boolean,
      required: false,
      default: true
    },
    withSendCopyButton: {
      type: Boolean,
      required: false,
      default: true
    },
    withConfetti: {
      type: Boolean,
      required: false,
      default: false
    },
    canSendEmail: {
      type: Boolean,
      required: false,
      default: false
    },
    fetchOptions: {
      type: Object,
      required: false,
      default: () => ({})
    },
    completedButton: {
      type: Object,
      required: false,
      default: () => ({})
    },
    completedMessage: {
      type: Object,
      required: false,
      default: () => ({})
    },
    nativePlatform: {
      type: String,
      required: false,
      default: ''
    }
  },
  data () {
    return {
      isSendingCopy: false,
      isDownloading: false,
      isDownloadMenuOpen: false,
      downloadKinds: ['documents', 'audit', 'combined'],
      notice: '',
      isNoticeError: false
    }
  },
  computed: {
    isNativeApp () {
      return !!this.nativePlatform && !!window.webkit?.messageHandlers?.download
    },
    isWebView () {
      return /webview|wv|ip((?!.*Safari)|(?=.*like Safari))/i.test(window.navigator.userAgent)
    },
    signedOnDate () {
      // StevensED: one long date style, as on the standalone completed page ("November 30, 2026").
      const date = new Date()
      const lang = document.documentElement.lang || 'en'
      const month = date.toLocaleDateString(lang, { month: 'long' })

      if (/^en(-US)?$/i.test(lang)) return `${month} ${date.getDate()}, ${date.getFullYear()}`

      return [date.getDate(), month, date.getFullYear()].join(' ')
    }
  },
  async mounted () {
    if (this.withConfetti) {
      const { default: confetti } = await import('canvas-confetti')

      confetti({
        particleCount: 50,
        startVelocity: 30,
        spread: 140
      })
    }

    document.querySelectorAll('#decline_button, #decline_button_mobile, #delegate_button, #delegate_button_mobile').forEach((button) => {
      button.setAttribute('disabled', 'true')
    })
  },
  methods: {
    sanitizeUrl,
    // StevensED: results are shown on the page (announced to screen readers) instead of a browser alert.
    showNotice (message, isError = false) {
      this.notice = ''
      this.isNoticeError = isError

      this.$nextTick(() => {
        this.notice = message
      })
    },
    sendCopyToEmail () {
      this.isSendingCopy = true

      fetch(this.baseUrl + `/send_submission_email.json?submitter_slug=${this.submitterSlug}`, {
        method: 'POST'
      }).then(() => {
        this.showNotice(this.t('email_has_been_sent'))
      }).finally(() => {
        this.isSendingCopy = false
      })
    },
    download (kind = null) {
      this.isDownloading = true
      this.notice = ''

      const src = this.baseUrl + `/s/${this.submitterSlug}/documents` + (typeof kind === 'string' ? `?kind=${kind}` : '')

      if (this.isNativeApp) {
        document.addEventListener('native:download-end', () => { this.isDownloading = false }, { once: true })

        return window.webkit.messageHandlers.download.postMessage({ src })
      }

      fetch(src, {
        method: 'GET',
        ...this.fetchOptions
      }).then(async (response) => {
        if (response.ok) {
          const urls = await response.json()
          const isMobileSafariIos = 'ontouchstart' in window && navigator.maxTouchPoints > 0 && /AppleWebKit/i.test(navigator.userAgent)
          const isSafariIos = isMobileSafariIos || /iPhone|iPad|iPod/i.test(navigator.userAgent)

          if (isSafariIos && urls.length > 1) {
            this.downloadSafariIos(urls)
          } else {
            this.downloadUrls(urls)
          }
        } else if (response.status === 404 && typeof kind === 'string' && kind !== 'documents') {
          this.showNotice(this.t('available_once_everyone_has_signed'))
        } else {
          this.showNotice(this.t('failed_to_download_files'), true)
        }
      }).finally(() => {
        this.isDownloading = false
      })
    },
    downloadUrls (urls) {
      const fileRequests = urls.map((url) => {
        return () => {
          return fetch(url).then(async (resp) => {
            const blobUrl = URL.createObjectURL(await resp.blob())
            const link = document.createElement('a')

            link.href = blobUrl
            link.setAttribute('download', decodeURI(url.split('/').pop()))

            link.click()

            URL.revokeObjectURL(blobUrl)
          })
        }
      })

      fileRequests.reduce(
        (prevPromise, request) => prevPromise.then(() => request()),
        Promise.resolve()
      ).finally(() => {
        this.isDownloading = false
      })
    },
    downloadSafariIos (urls) {
      const fileRequests = urls.map((url) => {
        return fetch(url).then(async (resp) => {
          const blob = await resp.blob()
          const blobUrl = URL.createObjectURL(blob.slice(0, blob.size, 'application/octet-stream'))
          const link = document.createElement('a')

          link.href = blobUrl
          link.setAttribute('download', decodeURI(url.split('/').pop()))

          return link
        })
      })

      Promise.all(fileRequests).then((links) => {
        links.forEach((link, index) => {
          setTimeout(() => {
            link.click()

            URL.revokeObjectURL(link.href)
          }, index * 50)
        })
      }).finally(() => {
        this.isDownloading = false
      })
    }
  }
}
</script>
