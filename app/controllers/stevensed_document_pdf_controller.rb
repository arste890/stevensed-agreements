# frozen_string_literal: true

# Serves a document's original PDF to pdf.js on the signing, submission and template pages.
# See Stevensed::DocumentPdf for the access and integrity rules.
class StevensedDocumentPdfController < ActionController::API
  include ActiveStorage::SetCurrent

  def show
    attachment = Stevensed::DocumentPdf.find_attachment(params[:signed_key])

    return head :not_found unless attachment

    data = Stevensed::DocumentPdf.read(attachment)

    response.headers['Cache-Control'] = 'private, max-age=3600'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    response.headers['Content-Security-Policy'] = "default-src 'none'; sandbox"
    response.headers['X-Robots-Tag'] = 'noindex, nofollow'
    response.headers['X-Stevensed-Sha256'] = Stevensed::DocumentPdf.sha256(attachment)

    # ?download=1: Download PDF on the signing page, a copy the signer keeps before signing.
    if params[:download].present?
      send_data data, type: Stevensed::DocumentPdf::CONTENT_TYPE, disposition: 'attachment',
                      filename: Stevensed::DocumentPdf.download_filename(attachment, document_name(attachment))
    else
      send_data data, type: Stevensed::DocumentPdf::CONTENT_TYPE, disposition: 'inline', filename: 'document.pdf'
    end
  rescue Stevensed::DocumentPdf::IntegrityError => e
    Rails.logger.error("[stevensed_document_pdf] #{e.message}")

    head :conflict
  end

  private

  # The name the template gives the document, when the attachment belongs to a template or submission.
  def document_name(attachment)
    record = attachment.record
    schema = record.try(:template_schema).presence || record.try(:schema)

    Array(schema).find { |item| item['attachment_uuid'] == attachment.uuid }&.dig('name')
  end
end
