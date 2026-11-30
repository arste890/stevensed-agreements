# frozen_string_literal: true

describe Stevensed::AuditReissue do
  let(:account) { create(:account, timezone: 'Mountain Time (US & Canada)') }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:, submitter_count: 1, attachment_count: 1) }
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: author) }
  let(:submitter) { submission.submitters.first }
  let(:signed_bytes) { "%PDF-1.7\n% signed by DocuSeal\n" }
  let(:result_b64) { Base64.urlsafe_encode64(Digest::SHA256.digest(signed_bytes)) }
  let(:user_agent) { 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko)' }

  # A synthetic original in DocuSeal's layout, one text line per line, the user agent wrapped onto two lines.
  def original_pdf(email:, ip: '198.51.100.7')
    lines = ['DocuSeal Audit Log', 'Envelope ID: 4242', 'signed.pdf Original SHA256:',
             Base64.urlsafe_encode64(Digest::SHA256.digest('original')), 'Result SHA256:', result_b64,
             'Generated at: November 17, 2026 at 7:05 PM MST', 'Parent', email, "IP: #{ip}",
             'Session ID: ac3962d7e5db490811248391ddf65502', "User agent: #{user_agent}",
             'Chrome/157.0.0.0 Safari/537.36', 'Time zone: America/Denver', 'Event Log',
             'November 15, 2026 at 7:13 PM MST Submission completed']

    composer = HexaPDF::Composer.new
    lines.each { |line| composer.text(line, font_size: 9) }

    io = StringIO.new
    composer.document.write(io, validate: false)
    io.string
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))

    submitter.update!(completed_at: Time.current, metadata: { 'imported_from_docuseal_cloud_id' => 99 })
    SubmissionEvent.create!(submitter:, submission:, event_type: :complete_form,
                            event_timestamp: submitter.completed_at)
    submission.update!(completed_at: submitter.completed_at)

    ActiveStorage::Attachment.create!(
      name: 'documents', record: submitter,
      blob: ActiveStorage::Blob.create_and_upload!(io: StringIO.new(signed_bytes), filename: 'signed.pdf'),
      metadata: { 'sha256' => result_b64 }
    )
  end

  def attach_original(bytes)
    ActiveStorage::Attachment.create!(
      name: 'audit_trail', record: submission,
      blob: ActiveStorage::Blob.create_and_upload!(io: StringIO.new(bytes), filename: 'audit-log.pdf')
    )
  end

  def pdf_text(bytes)
    Pdfium::Document.open_bytes(bytes) do |doc|
      Array.new(doc.page_count) { |i| doc.get_page(i).then { |page| page.text.tap { page.close } } }
    end.join("\n")
  end

  it 'transcribes each detail verbatim with its page and line' do
    original = attach_original(original_pdf(email: submitter.email))
    record = described_class.transcribe(submission.reload, original)
    signer = record['signers'].first

    expect(signer.dig('ip', 'text')).to eq(['198.51.100.7'])
    expect(signer.dig('ip', 'source')).to eq([{ 'page' => 1, 'line' => 10 }])
    expect(signer.dig('user_agent', 'text')).to eq([user_agent, 'Chrome/157.0.0.0 Safari/537.36'])
    expect(signer.dig('email_verification', 'text')).to eq([described_class::NOT_RECORDED])
    expect(signer['submitter_id']).to eq(submitter.id)
    expect(record['documents'].first['stored_sha256']).to eq(Digest::SHA256.hexdigest(signed_bytes))
  end

  it 'refuses a record whose signers differ from the original' do
    original = attach_original(original_pdf(email: 'someone.else@example.com'))

    expect { described_class.transcribe(submission.reload, original) }
      .to raise_error(described_class::MismatchError, /signer emails differ/)
  end

  it 'reissues the log with DocuSeal named, the original embedded and appended, and the original untouched' do
    bytes = original_pdf(email: submitter.email)
    original = attach_original(bytes)
    checksum = original.blob.checksum

    described_class.reissue!(submission, expected_sha256: Digest::SHA256.hexdigest(bytes), dry_run: false)
    submission.reload

    expect(submission.original_audit_trail.blob_id).to eq(original.blob_id)
    expect(submission.original_audit_trail.blob.checksum).to eq(checksum)

    reissued = submission.audit_trail.blob.download
    text = pdf_text(reissued)

    expect(text).to include('Reissued from the original audit log issued by DocuSeal')
    expect(text).to include('DocuSeal (cloud), under DocuSeal\'s certificate')
    expect(text).to include('Annex: original audit trail as issued by DocuSeal')
    expect(text).to include('198.51.100.7', 'ac3962d7e5db490811248391ddf65502', 'Envelope ID: 4242')
    expect(text).not_to include('Documents sealed with the StevensED signing certificate')

    embedded = HexaPDF::Document.new(io: StringIO.new(reissued)).files.find do |spec|
      spec.path == described_class::EMBEDDED_FILENAME
    end

    expect(Digest::SHA256.hexdigest(embedded.embedded_file_stream.stream)).to eq(Digest::SHA256.hexdigest(bytes))
  end
end
