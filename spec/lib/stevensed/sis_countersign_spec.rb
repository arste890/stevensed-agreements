# frozen_string_literal: true

describe Stevensed::SisCountersign do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org') }
  let(:office_fields) do
    [['StevensED', 'signature', 'StevensED — Signature'], ['StevensED', 'date', 'StevensED — Date'],
     ['StevensED', 'text', 'StevensED — Printed name']]
  end

  around do |example|
    with_env(described_class::NAME_ENV => 'Alec Stevens', described_class::SIGNATURE_ENV => nil) { example.run }
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
  end

  # A template shaped like the Policy Library's: the StevensED block's fields are required.
  def form(external_id, family_role, family_fields, staff_fields = [])
    fields = family_fields.map { |name| [family_role, 'text', name] } + staff_fields + office_fields
    template = stevensed_form_template(account:, author: staff, external_id:, roles: [family_role, 'StevensED'],
                                       fields:)
    template.update!(fields: template.fields.map do |f|
      f.merge('required' => f['name'].start_with?('StevensED') || f['name'] == '1. Course')
    end)
    template
  end

  def sis_submission(form_key, version, role: 'Parent', stevensed_values: nil, age: 14, delivery: 'embed')
    body = { 'request_id' => "sisreq_#{SecureRandom.alphanumeric(16)}",
             'student' => { 'sis_id' => 'S0001001', 'name' => 'Test Student', 'age' => age },
             'household_id' => 'H000123', 'step' => 'enrollment', 'delivery' => delivery,
             'forms' => [{ 'form_key' => form_key, 'version' => version,
                           'signers' => [{ 'role' => role, 'person_id' => 'P0002002', 'name' => 'Test Parent',
                                           'email' => 'parent@example.org' }],
                           'stevensed_values' => stevensed_values }.compact] }
    plans, refusal = Stevensed::SisRequests.plan(body)
    raise refusal.code if refusal

    Stevensed::SisRequests.create!(body, plans, raw_body: body.to_json).last.first.reload
  end

  def family_signs!(submission)
    family = submission.submitters.min_by(&:id)
    family.update!(completed_at: Time.current)
    submission.update!(template_fields: submission.template_fields || submission.template.fields)

    ProcessSubmitterCompletionJob.new.perform('submitter_id' => family.id, 'is_last' => false)

    submission.reload
  end

  def office(submission)
    described_class.staff_submitter(submission)
  end

  def value(submission, name)
    field = submission.template_fields.find { |f| f['name'] == name }

    office(submission).values[field['uuid']]
  end

  it 'completes the StevensED slot after the last family signer, through the API completion path' do
    template = form('FRM-103-M_v8.0', 'Parent', ['1. Student legal name'])
    submission = sis_submission('FRM-103-M', '8.0', delivery: 'email')
    expect(office(submission).preferences['send_email']).to be(true)

    travel_to(Time.zone.parse('2026-12-04T05:30:00Z')) { family_signs!(submission) }

    slot = office(submission)
    expect(slot.completed_at).to be_present
    expect(submission.completed_at).to be_present
    expect(value(submission, 'StevensED — Printed name')).to eq('Alec Stevens')
    expect(value(submission, 'StevensED — Date')).to eq('2026-12-03')
    expect(ActiveStorage::Attachment.find_by(uuid: value(submission, 'StevensED — Signature'))).to be_present
    expect(slot.metadata['stevensed_countersigned']).to eq('automatic')

    event = slot.submission_events.find_by(event_type: 'stevensed_countersigned_automatically')
    expect(event.data).to include('printed_name' => 'Alec Stevens', 'basis' => described_class::BASIS,
                                  'request_id' => slot.metadata['stevensed_request_id'])
    expect(CGI.unescapeHTML(Stevensed::Records.event_text(event, 'StevensED LLC')))
      .to include('Countersigned automatically', 'Alec Stevens', "Alec Stevens's decision of December 3, 2026")
    expect(slot.submission_events.exists?(event_type: 'api_complete_form')).to be(true)

    expect(ProcessSubmitterCompletionJob.jobs.pluck('args').flatten)
      .to include('submitter_id' => slot.id, 'is_last' => true)
    expect(SendSubmitterInvitationEmailJob.jobs.pluck('args').flatten.pluck('submitter_id')).not_to include(slot.id)
    expect(template.reload.fields.none? { |f| f['readonly'] }).to be(true)
  end

  it 'generates the result documents and registers no consumer consent for the automatic signer' do
    form('FRM-104-M_v7.0', 'Parent', ['1. Student legal name'])
    submission = sis_submission('FRM-104-M', '7.0')
    family_signs!(submission)

    slot = office(submission)
    ProcessSubmitterCompletionJob.new.perform('submitter_id' => slot.id, 'is_last' => true)

    expect(slot.reload.documents).to be_present
    expect(StevensedEsignConsent.where(submitter_id: slot.id)).to be_empty
  end

  it 'leaves the slot for an official when the printed name is not set' do
    form('FRM-103-M_v8.0', 'Parent', ['1. Student legal name'])
    submission = sis_submission('FRM-103-M', '8.0')

    with_env(described_class::NAME_ENV => '') { family_signs!(submission) }

    expect(office(submission).completed_at).to be_nil
    expect(submission.completed_at).to be_nil
  end

  it 'leaves the slot for an official when a required StevensED field is empty, and fills it from the request' do
    form('FRM-201-M_v6.0', 'Payer 1', ['3. Payer name'],
         [['StevensED', 'text', '1. Academic term'], ['StevensED', 'text', '1. Course']])

    missing = sis_submission('FRM-201-M', '6.0', role: 'Payer 1', stevensed_values: { '1. Academic term' => 'Spring' })
    family_signs!(missing)
    expect(office(missing).completed_at).to be_nil

    terms = { '1. Academic term' => 'Spring', '1. Course' => 'Piano' }
    given = sis_submission('FRM-201-M', '6.0', role: 'Payer 1', stevensed_values: terms)
    family_signs!(given)
    expect(office(given).completed_at).to be_present
    expect(value(given, '1. Course')).to eq('Piano')
  end

  it 'keeps the FRM-202 Section 1 values, a date included, when it countersigns' do
    form('FRM-202-M_v7.0', 'Payer 1', ['3. Payer name'],
         [['StevensED', 'text', '1. Academic Term'], ['StevensED', 'date', '1. Term invoice date']])
    submission = sis_submission('FRM-202-M', '7.0', role: 'Payer 1',
                                                    stevensed_values: { '1. Academic Term' => 'Spring 2027',
                                                                        '1. Term invoice date' => '2027-01-04' })

    expect(value(submission, '1. Term invoice date')).to eq('2027-01-04')

    family_signs!(submission)

    expect(office(submission).completed_at).to be_present
    expect(value(submission, '1. Term invoice date')).to eq('2027-01-04')
    expect(value(submission, '1. Academic Term')).to eq('Spring 2027')
  end

  it 'never countersigns FRM-108 or a form outside the list, or a submission the SIS did not create' do
    form('FRM-108_v5.0', 'Parent', ['1. Student legal name'])
    form('FRM-106-M_v7.0', 'Parent', ['1. Student legal name'])
    frm103 = form('FRM-103-M_v8.0', 'Parent', ['1. Student legal name'])

    [sis_submission('FRM-108', '5.0', age: 10), sis_submission('FRM-106-M', '7.0')].each do |submission|
      family_signs!(submission)
      expect(office(submission).completed_at).to be_nil
    end

    plain = create(:submission, template: frm103, created_by_user: staff)
    frm103.submitters.each { |r| create(:submitter, submission: plain, account:, uuid: r['uuid']) }
    plain.submitters.min_by(&:id).update!(completed_at: Time.current)

    expect(described_class.call_locked(plain)).to be_nil
    expect(plain.submitters.max_by(&:id).reload.completed_at).to be_nil
  end
end
