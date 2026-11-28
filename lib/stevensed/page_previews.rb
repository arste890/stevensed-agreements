# frozen_string_literal: true

module Stevensed
  # StevensED: regenerates the page preview images of a document at the current preview width
  # (Templates::ProcessDocument::PREVIEW_WIDTH). The new images are attached before the old ones are removed, so a
  # signing page never finds a document without previews.
  module PagePreviews
    module_function

    def regenerate!(attachment)
      return 0 unless attachment.blob.content_type == Templates::ProcessDocument::PDF_CONTENT_TYPE

      old_ids = attachment.preview_images_attachments.pluck(:id)
      pages = attachment.metadata.dig('pdf', 'number_of_pages').to_i
      return 0 if pages.zero?

      doc = Pdfium::Document.open_bytes(attachment.download)
      Templates::ProcessDocument.generate_document_preview_images(attachment, 0..(pages - 1), doc:)

      ActiveStorage::Attachment.where(id: old_ids).find_each(&:purge_later)

      pages
    ensure
      doc&.close
    end

    # Regenerates every template document that is in use: templates that are not archived, and the documents of
    # submissions still waiting for a signature.
    def regenerate_all!(dry_run: true)
      templates = Template.where(archived_at: nil).preload(documents_attachments: :blob)
      pending = Submission.where(archived_at: nil, completed_at: nil).preload(:template)
      attachments = (templates.flat_map(&:documents) + pending.filter_map(&:template).flat_map(&:documents)).uniq(&:id)

      return { 'documents' => attachments.size } if dry_run

      pages = attachments.sum { |a| regenerate!(a) }

      { 'documents' => attachments.size, 'pages' => pages }
    end
  end
end
