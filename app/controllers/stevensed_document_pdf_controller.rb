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

    send_data data, type: Stevensed::DocumentPdf::CONTENT_TYPE, disposition: 'inline', filename: 'document.pdf'
  rescue Stevensed::DocumentPdf::IntegrityError => e
    Rails.logger.error("[stevensed_document_pdf] #{e.message}")

    head :conflict
  end
end
