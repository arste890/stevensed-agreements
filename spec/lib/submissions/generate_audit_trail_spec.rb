# frozen_string_literal: true

describe Submissions::GenerateAuditTrail do
  let(:account) { create(:account, timezone: 'Mountain Time (US & Canada)') }
  let(:author) { create(:user, account:) }
  let(:template) do
    create(:template, account:, author:, submitter_count: 2, attachment_count: 1,
                      only_field_types: %w[text date])
  end
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: author) }

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))

    submission.submitters.each_with_index do |submitter, index|
      submitter.update!(completed_at: Time.current - (10 - index).minutes, timezone: 'America/Denver')
      SubmissionEvent.create!(submitter:, submission:, event_type: :complete_form,
                              event_timestamp: submitter.completed_at,
                              data: { ip: "198.51.100.#{index + 10}", ua: 'Mozilla/5.0 RSpec' })
    end
  end

  def pdf_text(document)
    io = StringIO.new
    document.write(io, validate: false)

    Pdfium::Document.open_bytes(io.string) do |doc|
      Array.new(doc.page_count) { |i| doc.get_page(i).then { |page| page.text.tap { page.close } } }
    end
  end

  def build
    described_class.build_audit_trail(submission.reload)
  end

  it 'renders the StevensED header, sections and footer' do
    pages = pdf_text(build)
    text = pages.join("\n")

    expect(text).to include(Stevensed::PRODUCT_NAME)
    expect(text).to include(Stevensed::OFFICE.upcase)
    expect(text).to include(I18n.t('stevensed.audit_log.title'))
    expect(text).to include('Signers', I18n.t('event_log'), 'Signing certificate')
    expect(text).to include('198.51.100.10')
    expect(text).to include("Envelope #{submission.id}, page 1 of #{pages.size}")
    expect(text).to include('pki.stevensed.org')
    expect(text).not_to include('DocuSeal')
  end

  it 'summarises the signing certificate without private material' do
    text = pdf_text(build).join("\n")
    certificate = Accounts.load_signing_pkcs(account).certificate

    serial = certificate.serial.to_s(16).upcase.then { |hex| hex.length.odd? ? "0#{hex}" : hex }

    expect(text.gsub(/\s+/, '')).to include(serial.scan(/../).join(':'))
    expect(text.gsub(/\s+/, '')).to include(OpenSSL::Digest::SHA256.hexdigest(certificate.to_der).upcase
                                                                   .scan(/../).join(':'))
    expect(text).to include('Signing certificate', 'SHA-256 fingerprint', 'How to verify')
    expect(text).not_to match(/PRIVATE KEY|password/i)
  end

  it 'splits the fingerprint into two even halves of 16 bytes' do
    text = pdf_text(build).join("\n")
    bytes = OpenSSL::Digest::SHA256.hexdigest(Accounts.load_signing_pkcs(account).certificate.to_der).upcase.scan(/../)

    expect(text).to include("#{bytes[0, 16].join(':')}:\n#{bytes[16, 16].join(':')}")
      .or include("#{bytes[0, 16].join(':')}:\r\n#{bytes[16, 16].join(':')}")
  end

  it 'repeats a running header on continuation pages and sets every section as a table' do
    pages = pdf_text(build)
    text = pages.join("\n")

    header = "Certificate of Completion and Audit Log, envelope #{submission.id}"

    expect(pages.size).to be > 1
    expect(pages.first).not_to include(header)
    expect(pages.drop(1)).to all(include(header))
    expect(text).to include('Summary', 'TIME EVENT', 'Signing certificate', 'SIGNER 1 OF 2')
    expect(text).to include('IP address', 'User agent', 'Time zone')
    expect(text).not_to include('·')
  end

  it 'repeats the event log header row on every page and never leaves fewer than three rows on one' do
    submitter = submission.submitters.first
    60.times do |index|
      SubmissionEvent.create!(submitter:, submission:, event_type: :view_form,
                              event_timestamp: submitter.completed_at + index.minutes)
    end

    pages = pdf_text(build)
    log_pages = pages.select { |page| page.include?('Form viewed by') }

    expect(log_pages.size).to be > 1
    log_pages.each do |page|
      expect(page).to include('TIME').and include('EVENT')
      expect(page.scan('Form viewed by').size).to be >= Submissions::GenerateAuditTrail::MIN_ROWS
    end
  end

  it 'splits document hashes by character and hexadecimal values by whole bytes' do
    expect(described_class.even_halves(('A' * 22) + ('B' * 22))).to eq("#{'A' * 22}\n#{'B' * 22}")
    expect(described_class.hex_bytes('ABC')).to eq('0A:BC')
  end

  it 'embeds the brand fonts' do
    font_names = build.each(only_loaded: false).filter_map do |obj|
      obj[:BaseFont].to_s if obj.is_a?(HexaPDF::Dictionary) && obj[:Type] == :Font
    end

    expect(font_names.join(' ')).to include('Inter', 'CormorantGaramond', 'DejaVuSansMono')
  end

  it 'names each signer by legal name and leaves section numbers out of field labels' do
    signer = submission.submitters.first
    StevensedEsignConsent.create!(account:, submission:, submitter: signer, email: signer.email, kind: 'general',
                                  form_key: 'FRM-102-A', legal_name: 'Testa Q. Signer', signed_at: Time.current,
                                  source: 'signed')
    field = submission.template_fields.find { |f| f['submitter_uuid'] == signer.uuid && f['type'] == 'text' }
    field['name'] = "10. #{field['name']}"
    submission.update!(template_fields: submission.template_fields)
    signer.update!(values: signer.values.merge(field['uuid'] => 'Entered value'))

    text = pdf_text(build).join("\n")

    expect(text).to include('Testa Q. Signer')
    expect(text).to include(field['name'].delete_prefix('10. '), 'SUBMITTED ENTRIES')
    expect(text).not_to include('10. ')
  end

  it 'writes dates in the Chicago style, with a.m. and p.m.' do
    text = pdf_text(build).join("\n")

    completed_at = submission.submitters.first.completed_at.in_time_zone(account.timezone)

    expect(text).to include(Stevensed.format_date(completed_at))
    local = /\b[A-Z][a-z]+ \d{1,2}, \d{4}, \d{1,2}:\d{2}:\d{2}[ \u00A0][ap]\.m\.[ \u00A0][A-Z]+/
    # UTC times use non-breaking hyphens and spaces so that they never wrap.
    utc = /\(\d{4}[-\u2011]\d{2}[-\u2011]\d{2}[ \u00A0]\d{2}:\d{2}:\d{2}[ \u00A0]UTC\)/

    expect(text).to match(/#{local} #{utc}/)
  end

  it 'uses Letter for US time zones and A4 elsewhere' do
    expect(build.pages.first.box(:media).height).to eq(792)

    account.update!(timezone: 'Berlin')

    expect(build.pages.first.box(:media).height).to be_within(1).of(841.89)
  end

  it 'renders a shared-link envelope with every field type and a verified email' do
    link_template = create(:template, shared_link: true, account:, author:,
                                      except_field_types: %w[phone payment stamp])
    link_submission = create(:submission, template: link_template, source: :link, created_by_user: nil)
    signer = create(:submitter, submission: link_submission, uuid: link_template.submitters.first['uuid'],
                                completed_at: Time.current)
    upload = lambda do |name|
      blob = ActiveStorage::Blob.create_and_upload!(io: Rails.root.join('spec/fixtures', name).open, filename: name)
      ActiveStorage::Attachment.create!(blob:, name: :attachments, record: signer)
    end
    image = upload.call('sample-image.png')
    file = upload.call('sample-document.pdf')
    values = { 'signature' => image.uuid, 'initials' => image.uuid, 'image' => image.uuid, 'file' => [file.uuid],
               'date' => Date.current.iso8601, 'checkbox' => true, 'multiple' => %w[Red Blue], 'number' => 3 }
    signer.update!(values: link_template.fields.to_h { |f| [f['uuid'], values.fetch(f['type'], 'Male')] })
    %i[view_form email_verified start_form complete_form].each do |type|
      SubmissionEvent.create!(submitter: signer, submission: link_submission, event_type: type,
                              event_timestamp: Time.current, data: { ip: '203.0.113.5', ua: 'Mozilla/5.0', sid: 'a1' })
    end

    text = pdf_text(described_class.build_audit_trail(link_submission.reload)).join("\n")

    expect(text).to include('SIGNER 1 OF 1', 'One-time code sent to the email address above', 'IP 203.0.113.5')
    expect(text).to include('Method of adoption not recorded', 'Revocation status at sealing')
  end

  it 'states how each signature was adopted' do
    signer = submission.submitters.first
    field = submission.template_fields.find { |f| f['submitter_uuid'] == signer.uuid }
    blob = ActiveStorage::Blob.create_and_upload!(io: Rails.root.join('spec/fixtures/sample-image.png').open,
                                                  filename: 'signature.png')
    attachment = ActiveStorage::Attachment.create!(blob:, name: :attachments, record: signer,
                                                   metadata: { signature_method: 'typed' })
    field['type'] = 'signature'
    submission.update!(template_fields: submission.template_fields)
    signer.update!(values: signer.values.merge(field['uuid'] => attachment.uuid))

    expect(pdf_text(build).join("\n")).to include('Adopted by typing the name')
  end

  it 'prints only an institutional sender address' do
    create(:account_config, account:, key: AccountConfig::WITH_AUDIT_SENDER_KEY, value: true)
    author.update!(email: 'someone@example.com')

    text = pdf_text(build).join("\n")

    expect(text).to include(author.full_name)
    expect(text).not_to include('someone@example.com')
  end

  it 'names the certificate key and the issuing CA signature separately' do
    certificate = Stevensed::VaultSigning.certificate
    name_part = ->(name, key) { name.to_a.find { |e| e[0] == key }&.second }

    text = described_class.certificate_signature_text(certificate, Stevensed::VaultSigning.chain, name_part)

    expect(text).to eq('StevensED Document Signing CA (ECDSA P-384, SHA-384)')
    expect(I18n.t('stevensed.audit_log.public_key')).to eq('Key')
    expect(I18n.t('stevensed.audit_log.certificate_signed_by')).to eq('Certificate signed by')
  end
end
