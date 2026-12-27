# frozen_string_literal: true

# The whole path of a SIS form, on the Policy Library's own field maps: the request as the SIS builds it (curly
# apostrophes included), the family's signature through the signing page, the automatic countersignature, and the
# events the SIS reads.
describe 'StevensED SIS signing flow' do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org') }
  let(:secret) { 'test-sis-secret' }

  around do |example|
    with_env(Stevensed::Sis::SECRET_ENV => secret,
             Stevensed::SisEvents::URL_ENV => 'https://sis.test/events',
             Stevensed::SisEvents::SECRET_ENV => 'test-events-secret',
             Stevensed::SisCountersign::NAME_ENV => 'Test Official',
             Stevensed::SisCountersign::SIGNATURE_ENV => nil) { example.run }
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
  end

  def template_for(name)
    map = JSON.parse(Rails.root.join("spec/fixtures/stevensed/#{name}.json").read)
    required = map['fields'].select { |f| f['required'] }.pluck('name')
    template = stevensed_template_from_map(account:, author: staff, map: "#{name}.json", external_id: name)
    template.update!(fields: template.fields.map { |f| f.merge('required' => required.include?(f['name'])) })
    template
  end

  def post_request(form_key, version, stevensed_values, age: 15)
    body = sis_request(form_key:, version:, roles: ['Payer 1'], age:, stevensed_values:).to_json
    path = '/stevensed/sis/requests'
    post path, params: body, headers: sis_signed_headers('POST', path, body, key: secret)
    expect(response).to have_http_status(:created)

    Submission.find(response.parsed_body['forms'].first['submission_id'])
  end

  def uuid_of(submission, name)
    (submission.template_fields.presence || submission.template.fields).find { |f| f['name'] == name }['uuid']
  end

  # The terms the family agrees to cannot change after the first signature.
  def expect_readonly(submission, name)
    expect(submission.template_fields.find { |f| f['name'] == name }).to include('readonly' => true)
  end

  # The Payer accepts the electronic records consent, then signs, through the public signing page.
  def payer_signs!(submission)
    payer = submission.submitters.min_by(&:id)

    post submit_form_esign_consent_index_path(payer.slug), params: { step: 'checkbox', agree: '1' }
    get submit_form_path(payer.slug)
    expect(response).to have_http_status(:ok)

    blob = ActiveStorage::Blob.create_and_upload!(io: Rails.root.join('spec/fixtures/sample-image.png').open,
                                                  filename: 'signature.png')
    signature = ActiveStorage::Attachment.create!(blob:, name: 'attachments', record: payer)

    put submit_form_path(payer.slug), params: {
      completed: 'true',
      values: { uuid_of(submission, 'Payer 1 — Signature') => signature.uuid,
                uuid_of(submission, 'Payer 1 — Date') => Date.current.iso8601,
                uuid_of(submission, 'Payer 1 — Printed name') => 'Signer 1' }
    }
    expect(response).to have_http_status(:ok), response.body

    ProcessSubmitterCompletionJob.drain
    submission.reload
  end

  it 'FRM-201 for a minor: signed by the Payer, countersigned, sealed, and reported', sidekiq: :fake do
    template_for('FRM-201-M_v6.0')
    submission = post_request('FRM-201-M', '6.0', {
                                '1. Student legal name' => 'Test Student',
                                '1. Academic term' => 'Spring 2027',
                                '1. Course' => 'Piano',
                                '1. Lesson length' => '45 minutes',
                                '1. Weekly lesson day and time' => 'Monday 4:00 p.m.',
                                '1. Last day to withdraw (Academic Calendar, as published when registration opened)' =>
                                  'March 5, 2027',
                                '1. Delivery and location (online / studio / student’s home or other location)' =>
                                  'Online'
                              })
    expect_readonly(submission, "1. Delivery and location (online / studio / student's home or other location)")

    payer_signs!(submission)

    office = Stevensed::Sis.staff_submitter(submission)
    expect(submission).to have_attributes(archived_at: nil, completed_at: be_present)
    expect(office.values[uuid_of(submission, "1. Delivery and location (online / studio / student's home or other " \
                                             'location)')]).to eq('Online')
    expect(office.metadata['stevensed_countersigned']).to eq('automatic')

    events = StevensedSisEvent.order(:created_at, :id).to_a
    expect(events.map(&:event_type)).to eq(%w[submitter.completed submitter.completed submission.completed])
    expect(events.map(&:id)).to all(match(/\Aagr_\d+_[a-z_0-9]+\z/))
    expect(events.last.payload['submission'])
      .to include('form_key' => 'FRM-201-M', 'form_version' => '6.0', 'countersigned' => 'automatic')
    expect(events.last.payload['submission']['pdf_sha256']).to all(match(/\A\h{64}\z/))

    text = Pdfium::Document.open_bytes(submission.audit_trail.download) do |doc|
      Array.new(doc.page_count) { |i| doc.get_page(i).then { |page| page.text.tap { page.close } } }
    end.join(' ').squish
    expect(text).to include('Countersigned automatically for StevensED LLC', 'Test Official')
    expect(text).to include('No person signed at that time', 'Applied automatically by StevensED Agreements')
    expect(text).not_to include('via API')
    expect(text).to match(/Student age on record:? 13 to 17/)
  end

  it 'FRM-202: keeps the confirmation date that the SIS names with a curly apostrophe', sidekiq: :fake do
    template_for('FRM-202-M_v7.0')
    submission = post_request('FRM-202-M', '7.0', {
                                '1. Student' => 'Test Student', '1. Payer 1 full name' => 'Signer 1',
                                '1. Academic Term' => 'Spring 2027',
                                '1. Date the Term’s FRM-201 was confirmed' => '2027-01-04',
                                '1. Term invoice number' => 'INV-1', '1. Term invoice date' => '2027-01-05'
                              })
    expect_readonly(submission, "1. Date the Term's FRM-201 was confirmed")

    payer_signs!(submission)

    office = Stevensed::Sis.staff_submitter(submission)
    expect(office.values[uuid_of(submission, "1. Date the Term's FRM-201 was confirmed")]).to eq('2027-01-04')
    expect(office.completed_at).to be_present
  end
end
