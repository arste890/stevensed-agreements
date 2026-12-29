# frozen_string_literal: true

describe Stevensed::SisCountersign do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org') }
  let(:office_fields) do
    [['StevensED', 'signature', 'StevensED — Signature'], ['StevensED', 'date', 'StevensED — Date'],
     ['StevensED', 'text', 'StevensED — Printed name']]
  end

  around do |example|
    with_env(described_class::NAME_ENV => 'Test Official', described_class::SIGNATURE_ENV => nil) { example.run }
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

  def family_signs!(submission, consent: true)
    family = submission.submitters.min_by(&:id)
    SubmissionEvent.create!(submitter: family, event_type: :accept_esign_consent, data: {}) if consent
    family.update!(completed_at: Time.current)
    submission.update!(template_fields: submission.template_fields || submission.template.fields)

    ProcessSubmitterCompletionJob.new.perform('submitter_id' => family.id, 'is_last' => false)

    submission.reload
  end

  def office(submission)
    Stevensed::Sis.staff_submitter(submission)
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
    expect(value(submission, 'StevensED — Printed name')).to eq('Test Official')
    expect(value(submission, 'StevensED — Date')).to eq('2026-12-03')
    expect(ActiveStorage::Attachment.find_by(uuid: value(submission, 'StevensED — Signature'))).to be_present
    expect(slot.metadata['stevensed_countersigned']).to eq('automatic')

    event = slot.submission_events.find_by(event_type: 'stevensed_countersigned_automatically')
    expect(event.data).to include('printed_name' => 'Test Official', 'basis' => described_class::BASIS,
                                  'request_id' => slot.metadata['stevensed_request_id'])
    expect(CGI.unescapeHTML(Stevensed::Records.event_text(event, 'StevensED LLC')))
      .to include('Countersigned automatically', 'Test Official', 'No person signed at that time')
    expect(slot.submission_events.exists?(event_type: 'api_complete_form')).to be(false)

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

  context 'with a signed FRM-103' do
    let(:submission) do
      form('FRM-103-M_v8.0', 'Parent', ['1. Student legal name'])
      sis_submission('FRM-103-M', '8.0')
    end

    def completion_jobs
      ProcessSubmitterCompletionJob.jobs.pluck('args').flatten.select { |a| a['submitter_id'] == office(submission).id }
    end

    it 'leaves the slot for an official when a family signer never accepted electronic records' do
      family_signs!(submission, consent: false)

      expect(office(submission).completed_at).to be_nil
    end

    def saved_without_completion!
      allow(ProcessSubmitterCompletionJob).to receive(:perform_async).and_raise(RedisClient::CannotConnectError)
      family_signs!(submission)
      expect(office(submission).completed_at).to be_present
      allow(ProcessSubmitterCompletionJob).to receive(:perform_async).and_call_original
    end

    def sweep
      StevensedSisSweepJob.new.perform
    end

    it 'finds a signature that was saved and whose completion was never queued' do
      saved_without_completion!

      # Another signer's job can still be finishing the first try, so a recent signature waits.
      sweep
      expect(completion_jobs).to be_empty

      travel 10.minutes
      sweep
      expect(completion_jobs).to eq([{ 'submitter_id' => office(submission).id, 'is_last' => true }])

      ProcessSubmitterCompletionJob.drain
      expect(StevensedSisEvent.exists?("agr_#{submission.id}_completed")).to be(true)
      expect(submission.reload.audit_trail).to be_attached

      travel 2.hours
      sweep
      expect(completion_jobs).to be_empty
    end

    it 'queues a slow completion once for all callers, and again only when that claim has ended' do
      saved_without_completion!
      travel 10.minutes

      StevensedSisCountersignJob.new.perform('submission_id' => submission.id)
      StevensedSisCountersignJob.new.perform('submission_id' => submission.id)
      sweep
      expect(completion_jobs.size).to eq(1)

      # The process that claimed it stopped, and its job is gone.
      ProcessSubmitterCompletionJob.clear
      travel 2.hours
      sweep
      expect(completion_jobs.size).to eq(1)
    end

    it 'sends the completion emails and webhooks once when two completion jobs run' do
      create(:webhook_url, account:, events: %w[form.completed submission.completed])
      family_signs!(submission)
      SendFormCompletedWebhookRequestJob.clear
      job = completion_jobs.sole
      webhooks = [SendFormCompletedWebhookRequestJob, SendSubmissionCompletedWebhookRequestJob]

      ProcessSubmitterCompletionJob.new.perform(job)
      emails = ActionMailer::Base.deliveries.size + ActiveJob::Base.queue_adapter.try(:enqueued_jobs).to_a.size
      expect(webhooks.map { |w| w.jobs.size }).to eq([1, 1])

      ProcessSubmitterCompletionJob.new.perform(job)
      expect(webhooks.map { |w| w.jobs.size }).to eq([1, 1])
      expect(ActionMailer::Base.deliveries.size + ActiveJob::Base.queue_adapter.try(:enqueued_jobs).to_a.size)
        .to eq(emails)
    end

    it 'does not mark a completion sent if the queue turns down the document copy' do
      family_signs!(submission)
      job = completion_jobs.sole
      mail = instance_double(ActionMailer::MessageDelivery, deliver_later!: false)
      allow(SubmitterMailer).to receive(:documents_copy_email).and_return(mail)
      expect { ProcessSubmitterCompletionJob.new.perform(job) }.to raise_error('SIS completion was not queued')
      expect(submission.reload.preferences['stevensed_completion_sent_at']).to be_nil

      allow(SubmitterMailer).to receive(:documents_copy_email).and_call_original
      expect { ProcessSubmitterCompletionJob.new.perform(job) }
        .to change { submission.reload.preferences['stevensed_completion_sent_at'] }.from(nil)
    end

    it 'sends them on the next try when a job stops partway' do
      family_signs!(submission)
      job = completion_jobs.sole
      stopped = ProcessSubmitterCompletionJob.new
      allow(stopped).to receive(:enqueue_completed_webhooks).and_raise(RedisClient::CannotConnectError)
      expect { stopped.perform(job) }.to raise_error(RedisClient::CannotConnectError)

      expect { ProcessSubmitterCompletionJob.new.perform(job) }
        .to change { submission.reload.preferences['stevensed_completion_sent_at'] }.from(nil)
    end

    it 'countersigns after the expiry date when the family signed before it' do
      submission.update!(expire_at: 1.minute.ago)
      family_signs!(submission)

      expect(office(submission).completed_at).to be_present
    end
  end
end
