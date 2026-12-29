# frozen_string_literal: true

# The whole path of a SIS form, on the Policy Library's own field maps: the request as the SIS builds it (curly
# apostrophes included), the family's signature through the signing page, the automatic countersignature, and the
# events the SIS reads.
describe 'StevensED SIS signing flow' do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org') }
  let(:secret) { 'test-sis-secret' }
  let(:enrollment_values) do
    {
      '1. Student legal name' => 'Test Student',
      '1. Academic term' => 'Spring 2027',
      '1. Course' => 'Piano',
      '1. Lesson length' => '45 minutes',
      '1. Weekly lesson day and time' => 'Monday 4:00 p.m.',
      '1. Last day to withdraw (Academic Calendar, as published when registration opened)' =>
        'March 5, 2027',
      '1. Delivery and location (online / studio / student’s home or other location)' =>
        'Online'
    }
  end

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
    values = payer_ready!(submission, payer)

    put submit_form_path(payer.slug), params: { completed: 'true', values: }
    expect(response).to have_http_status(:ok), response.body

    ProcessSubmitterCompletionJob.drain
    submission.reload
  end

  # Consents, opens the form, and returns the answers that finish it.
  def payer_ready!(submission, payer)
    post submit_form_esign_consent_index_path(payer.slug), params: { step: 'checkbox', agree: '1' }
    get submit_form_path(payer.slug)
    expect(response).to have_http_status(:ok)

    blob = ActiveStorage::Blob.create_and_upload!(io: Rails.root.join('spec/fixtures/sample-image.png').open,
                                                  filename: 'signature.png')
    signature = ActiveStorage::Attachment.create!(blob:, name: 'attachments', record: payer)

    { uuid_of(submission, 'Payer 1 — Signature') => signature.uuid,
      uuid_of(submission, 'Payer 1 — Date') => Date.current.iso8601,
      uuid_of(submission, 'Payer 1 — Printed name') => 'Signer 1' }
  end

  it 'FRM-201 for a minor: signed by the Payer, countersigned, sealed, and reported', sidekiq: :fake do
    template_for('FRM-201-M_v6.0')
    submission = post_request('FRM-201-M', '6.0', enrollment_values)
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

  it 'keeps a signature saved while the job queue is down, and finishes the form later', sidekiq: :fake do
    create(:webhook_url, account:, events: %w[form.started form.completed])
    template_for('FRM-201-M_v6.0')
    submission = post_request('FRM-201-M', '6.0', enrollment_values)
    payer = submission.submitters.min_by(&:id)
    values = payer_ready!(submission, payer)

    queue_down do
      put submit_form_path(payer.slug), params: { completed: 'true', values: }
      expect(response).to have_http_status(:ok)
      get submit_form_completed_path(payer.slug)
      expect(response).to have_http_status(:ok)
    end
    expect(payer.reload.completed_at).to be_present

    StevensedSisSweepJob.new.perform
    expect(ProcessSubmitterCompletionJob.jobs).to be_empty

    travel 6.minutes
    StevensedSisSweepJob.new.perform
    expect(ProcessSubmitterCompletionJob.jobs.pluck('args')).to eq([[{ 'submitter_id' => payer.id }]])

    ProcessSubmitterCompletionJob.drain
    expect(StevensedSisEvent.pluck(:id)).to include("agr_#{submission.id}_submitter_#{payer.id}_completed")
    expect(submission.reload.completed_at).to be_present

    travel 6.minutes
    StevensedSisSweepJob.new.perform
    expect(ProcessSubmitterCompletionJob.jobs).to be_empty
  end

  describe 'the electronic records consent' do
    let(:submission) do
      template_for('FRM-201-M_v6.0')
      post_request('FRM-201-M', '6.0', {})
    end
    let(:payer) { submission.submitters.min_by(&:id) }

    let(:student) do
      stevensed_form_template(account:, author: staff, external_id: 'FRM-106-M_v7.0', roles: %w[Parent Student],
                              fields: [['Parent', 'text', '1. Student legal name'], ['Student', 'text', '2. Initials']])
      form = sis_submissions(sis_request(form_key: 'FRM-106-M', version: '7.0', roles: %w[Parent Student])).first
      form.submitters.max_by(&:id)
    end

    def expect_consent_refusal
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to include('electronic records')
    end

    it 'is required to finish a form, and not to save a draft', sidekiq: :fake do
      name = uuid_of(submission, 'Payer 1 — Printed name')

      put submit_form_path(payer.slug), params: { values: { name => 'Signer 1' } }
      expect(response).to have_http_status(:ok)
      expect(payer.reload.values).to include(name => 'Signer 1')

      put submit_form_path(payer.slug), params: { completed: 'true', values: { name => 'Signer 1' } }
      expect_consent_refusal
      expect(payer.reload.completed_at).to be_nil
      expect(ProcessSubmitterCompletionJob.jobs).to be_empty
    end

    it 'is required on the path that names the next signer too', sidekiq: :fake do
      post submit_form_invite_index_path(payer.slug), params: { submission: { submitters: [{ uuid: 'x', email: '' }] } }

      expect_consent_refusal
      expect(payer.reload.completed_at).to be_nil
    end

    def student_visit
      post submit_form_esign_consent_index_path(student.slug), params: { step: 'checkbox', agree: '1' }
    end

    it 'asks the parent on the next visit after an invitation queue outage', sidekiq: :fake do
      template = stevensed_form_template(account:, author: staff, external_id: 'FRM-102-M_v4.1', roles: %w[Parent],
                                         fields: [['Parent', 'text', '10. Full legal name']])
      allow(SendSubmitterInvitationEmailJob).to receive(:perform_async).and_raise(RedisClient::CannotConnectError)
      expect { student_visit }.to raise_error(RedisClient::CannotConnectError)
      expect(student.reload.metadata).not_to have_key('stevensed_parent_consent_requested')
      consent = template.submissions.sole.submitters.sole
      expect(consent.sent_at).to be_nil

      allow(SendSubmitterInvitationEmailJob).to receive(:perform_async).and_call_original
      expect { 2.times { student_visit } }.to change { SendSubmitterInvitationEmailJob.jobs.size }.by(1)
      expect(SendSubmitterInvitationEmailJob.jobs.last['args']).to eq([{ 'submitter_id' => consent.id }])
      expect(student.reload.metadata['stevensed_parent_consent_requested']).to be_present
    end

    it 'retries the staff alert when no parent consent form is available and the queue fails', sidekiq: :fake do
      alert = instance_double(ActionMailer::MessageDelivery)
      allow(Stevensed::ConsentMailer).to receive(:parent_consent_missing_email).and_return(alert)
      allow(alert).to receive(:deliver_later!).and_raise(RedisClient::CannotConnectError)
      expect { student_visit }.to raise_error(RedisClient::CannotConnectError)
      expect(student.reload.metadata).not_to have_key('stevensed_parent_consent_requested')

      allow(alert).to receive(:deliver_later!).and_return(false, true)
      student_visit
      expect(student.reload.metadata).not_to have_key('stevensed_parent_consent_requested')
      2.times { student_visit }
      expect(alert).to have_received(:deliver_later!).exactly(3).times
      expect(student.reload.metadata['stevensed_parent_consent_requested']).to be_present
    end

    it 'cannot be accepted by a minor whose parent has not given it', sidekiq: :fake do
      student_visit
      expect_consent_refusal

      put submit_form_path(student.slug), params: { completed: 'true', values: {} }
      expect_consent_refusal
      expect(student.reload.completed_at).to be_nil
      expect(Stevensed::Consents.accepted?(student)).to be(false)
    end
  end

  describe 'an emailed link opened while signed in' do
    let(:submission) do
      template_for('FRM-201-M_v6.0')
      post_request('FRM-201-M', '6.0', {})
    end
    let(:payer) { submission.submitters.min_by(&:id) }
    let(:other_account_title) { 'This form is for a&nbsp;different email address' }

    it 'is refused for another account, on the page and on the server', sidekiq: :fake do
      payer
      stevensed_sign_in(email: 'student@example.org', sub: 'u_student', role: 'student', known_adult: true)

      get submit_form_path(payer.slug)
      expect(response.body).to include(other_account_title, 'student@example.org', TextUtils.mask_email(payer.email),
                                       'Sign out and open the form', submit_form_sign_out_path(payer.slug))
      expect(response.body).not_to include('<submission-form', payer.email)

      post submit_form_esign_consent_index_path(payer.slug), params: { step: 'checkbox', agree: '1' }
      expect(response).to have_http_status(:unprocessable_content)

      put submit_form_path(payer.slug), params: { completed: 'true', values: {} }
      expect(response).to have_http_status(:unprocessable_content)

      post submit_form_decline_index_path(payer.slug), params: { reason: 'No' }
      expect(payer.reload).to have_attributes(completed_at: nil, declined_at: nil)
    end

    it 'signs out and opens the same form, whatever address the request names', sidekiq: :fake do
      stevensed_sign_in(email: 'student@example.org', sub: 'u_student', role: 'student', known_adult: true)

      post submit_form_sign_out_path(payer.slug), params: { redir: 'https://elsewhere.example', return_to: '//x.example' }
      expect(response).to redirect_to(submit_form_path(payer.slug))
      get my_agreements_path
      expect(response.body).not_to include('student@example.org')

      get submit_form_path(payer.slug)
      expect(response.body).not_to include(other_account_title)

      expect { post submit_form_sign_out_path('no-such-form') }.to raise_error(ActiveRecord::RecordNotFound)
    end

    it 'works for the signer, signed in or not', sidekiq: :fake do
      payer
      stevensed_sign_in(email: payer.email.upcase, sub: 'u_parent')
      get submit_form_path(payer.slug)
      expect(response.body).not_to include(other_account_title)

      delete destroy_user_session_path
      payer_signs!(submission)
      expect(payer.reload.completed_at).to be_present
    end

    it 'still opens the StevensED slot for signed-in staff, whose address is not the office mailbox', sidekiq: :fake do
      office = Stevensed::Sis.staff_submitter(submission)
      office.update!(email: 'office@example.org')
      sign_in(staff)

      get submit_form_path(office.slug)
      expect(response.body).not_to include(other_account_title)

      get submit_form_path(payer.slug)
      expect(response.body).to include(other_account_title)
    end
  end
end
