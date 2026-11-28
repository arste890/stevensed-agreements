# frozen_string_literal: true

module Stevensed
  # The original PDF of a document, for drawing its pages with pdf.js instead of page images.
  #
  # Access uses the document's existing signed key (purpose :attachment, [id, uuid], expires after
  # 6 hours): the same capability that already opens the document's page images. Only the
  # [id, uuid] form is accepted, never a bare uuid.
  #
  # Integrity: the bytes are checked against the blob's upload checksum before they are served, and
  # their SHA-256 is kept in the blob metadata so pages can pass it to the browser, which refuses to
  # draw a PDF whose hash differs (and keeps the page images).
  module DocumentPdf
    CONTENT_TYPE = 'application/pdf'
    SHA256_KEY = 'stevensed_sha256'
    MAX_SIZE = 50.megabytes

    class IntegrityError < StandardError; end

    module_function

    def find_attachment(signed_key)
      data = ApplicationRecord.signed_id_verifier.verified(signed_key.to_s, purpose: :attachment)

      return unless data.is_a?(Array) && data.size == 2 && data.all?(&:present?)

      attachment_id, attachment_uuid = data

      attachment = ActiveStorage::Attachment.preload(:blob).find_by(id: attachment_id, uuid: attachment_uuid)

      attachment if attachment && pdf?(attachment)
    end

    def pdf?(attachment)
      attachment.blob.content_type == CONTENT_TYPE && attachment.blob.byte_size.to_i <= MAX_SIZE
    end

    # Returns the verified bytes; raises IntegrityError when they do not match the upload checksum.
    def read(attachment)
      blob = attachment.blob
      data = blob.download

      if blob.checksum.present? && blob.checksum != Digest::MD5.base64digest(data)
        raise IntegrityError, "checksum mismatch for blob #{blob.id}"
      end

      remember_sha256(blob, data)

      data
    end

    def sha256(attachment)
      return if attachment.nil?

      attachment.blob.metadata.to_h[SHA256_KEY].presence
    end

    def remember_sha256(blob, data)
      digest = Digest::SHA256.hexdigest(data)

      return digest if blob.metadata[SHA256_KEY] == digest

      blob.update_column(:metadata, blob.metadata.merge(SHA256_KEY => digest))

      digest
    end

    def path(attachment, download: false)
      Rails.application.routes.url_helpers.stevensed_document_pdf_path(
        signed_key: attachment.signed_key, **(download ? { download: 1 } : {})
      )
    end

    # A saved copy is named after the document (the name shown to the signer), never a storage key.
    def download_filename(attachment, name = nil)
      base = name.presence || File.basename(attachment.blob.filename.to_s, '.*')
      base = base.to_s.gsub(%r{[\\/:*?"<>|\x00-\x1f]}, ' ').squish.first(150).presence || 'document'

      "#{base}.pdf"
    end

    # Download PDF links for the unsigned documents of a signing page, in schema order.
    def downloads_for(submission, schema)
      schema.filter_map do |item|
        document = submission.schema_documents.find { |a| a.uuid == item['attachment_uuid'] }

        next unless document && pdf?(document)

        name = item['name'].presence || File.basename(document.blob.filename.to_s, '.*')

        { name:, path: path(document, download: true) }
      end
    end

    # Attributes for the <pdf-page> element that wraps a page image.
    def page_attributes(attachment, page_index)
      return {} unless attachment && pdf?(attachment)

      { 'data-pdf-url' => path(attachment), 'data-page' => page_index, 'data-sha256' => sha256(attachment) }.compact
    end
  end
end
