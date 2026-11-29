# frozen_string_literal: true

describe 'Document PDF for pdf.js pages' do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:, only_field_types: %w[text]) }
  let(:document) { template.documents.first }

  it 'serves the original PDF for a valid signed key without a session' do
    get stevensed_document_pdf_path(signed_key: document.signed_key)

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('application/pdf')
    expect(response.body.b).to eq(document.download.b)
    expect(response.headers['Cache-Control']).to include('private')
    expect(response.headers['X-Content-Type-Options']).to eq('nosniff')
    expect(response.headers['Content-Disposition']).to start_with('inline')
  end

  it 'records the SHA-256 of the bytes it served' do
    get stevensed_document_pdf_path(signed_key: document.signed_key)

    digest = Digest::SHA256.hexdigest(document.download)

    expect(response.headers['X-Stevensed-Sha256']).to eq(digest)
    expect(Stevensed::DocumentPdf.sha256(document.reload)).to eq(digest)
  end

  it 'refuses a tampered or unsigned key' do
    get stevensed_document_pdf_path(signed_key: "#{document.signed_key}x")
    expect(response).to have_http_status(:not_found)

    get stevensed_document_pdf_path(signed_key: document.uuid)
    expect(response).to have_http_status(:not_found)
  end

  it 'refuses a uuid-only signed key' do
    get stevensed_document_pdf_path(signed_key: document.signed_uuid)

    expect(response).to have_http_status(:not_found)
  end

  it 'refuses an expired key' do
    key = document.signed_key

    travel 7.hours do
      get stevensed_document_pdf_path(signed_key: key)
    end

    expect(response).to have_http_status(:not_found)
  end

  it 'refuses a key made for another purpose' do
    key = ApplicationRecord.signed_id_verifier.generate([document.id, document.uuid], expires_in: 1.hour,
                                                                                      purpose: :other)

    get stevensed_document_pdf_path(signed_key: key)

    expect(response).to have_http_status(:not_found)
  end

  it 'does not serve page images or other non-PDF attachments' do
    image = document.preview_images.first

    skip 'no stored preview image' unless image

    get stevensed_document_pdf_path(signed_key: image.signed_key)

    expect(response).to have_http_status(:not_found)
  end

  it 'refuses bytes that no longer match the upload checksum' do
    document.blob.update_column(:checksum, Digest::MD5.base64digest('something else'))

    get stevensed_document_pdf_path(signed_key: document.signed_key)

    expect(response).to have_http_status(:conflict)
  end

  describe 'pages drawn with pdf.js' do
    let(:submission) { create(:submission, template:, created_by_user: author) }
    let(:submitter) { create(:submitter, submission:, uuid: template.submitters.first['uuid'], account:) }

    def pdf_page_urls(body)
      Nokogiri::HTML(body).css('pdf-page[data-pdf-url]').pluck('data-pdf-url')
    end

    it 'wraps every page image on the signing page, with a working PDF link and its hash once known' do
      get stevensed_document_pdf_path(signed_key: template.documents.first.signed_key) # records the SHA-256

      get submit_form_path(submitter.slug)

      expect(response).to have_http_status(:ok)

      doc = Nokogiri::HTML(response.body)
      pages = doc.css('page-container pdf-page')

      expect(pages).not_to be_empty
      expect(pages.all? { |e| e.at_css('img') }).to be(true)
      expect(pages.first['data-page']).to eq('0')
      expect(pages.first['data-sha256']).to match(/\A\h{64}\z/)

      get pdf_page_urls(response.body).first
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('application/pdf')
    end

    it 'allows the pdf.js worker in the signing page CSP' do
      get submit_form_path(submitter.slug)

      expect(response.headers['Content-Security-Policy']).to match(/worker-src 'self' blob:/)
    end

    it 'offers Download (the full unsigned documents) in Other actions, even with partial download off' do
      create(:account_config, account:, key: AccountConfig::ALLOW_TO_PARTIAL_DOWNLOAD_KEY, value: false)

      get submit_form_path(submitter.slug)

      menu = Nokogiri::HTML(response.body).at_css('.se-other-actions__menu')

      expect(menu.css('a.se-download-pdf')).to be_empty
      expect(menu.at_css('[data-se-print]')).to be_nil

      download = menu.at_css('download-button')
      expect(download['data-src']).to eq(submit_form_download_index_path(submitter.slug))

      get download['data-src']
      expect(response).to have_http_status(:ok)

      urls = response.parsed_body
      expect(urls.size).to eq(template.schema.size)

      get urls.first
      expect(response.body.b).to eq(template.documents.first.download.b)
    end

    it 'records each copy downloaded before signing, with its SHA-256, in the audit log' do
      get submit_form_download_index_path(submitter.slug)

      event = submitter.submission_events.find_by!(event_type: 'stevensed_unsigned_copy_downloaded')
      file = event.data['files'].first

      expect(file['sha256']).to eq(Digest::SHA256.hexdigest(template.documents.first.download))
      expect(event.data['ip']).to be_present

      text = Stevensed::Records.event_text(event, 'Pat Parent')
      expect(text).to include('Copy downloaded before signing', 'Pat Parent', file['sha256'])
    end

    it 'saves the PDF under the document name with ?download=1' do
      get stevensed_document_pdf_path(signed_key: template.documents.first.signed_key, download: 1)

      expect(response.headers['Content-Disposition']).to start_with('attachment')
      expect(response.headers['Content-Disposition']).to include("#{template.schema.first['name']}.pdf")
    end

    it 'says paper copies are free in the paper-copy reply' do
      allow(Stevensed::Consents).to receive(:request_paper!)

      post submit_form_esign_consent_index_path(submitter.slug), params: { step: 'paper' }, as: :json

      expect(response.parsed_body['message']).to include('free of charge')
    end

    it 'wraps page images on the staff submission page' do
      sign_in(author)

      get submission_path(submission)

      expect(response).to have_http_status(:ok)
      expect(pdf_page_urls(response.body)).not_to be_empty
    end
  end
end
