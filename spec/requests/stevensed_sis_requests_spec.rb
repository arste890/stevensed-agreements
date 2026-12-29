# frozen_string_literal: true

require 'net/smtp'

describe 'StevensED SIS request endpoints' do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org', first_name: 'Reg') }
  let(:secret) { 'test-sis-secret' }
  let(:contract) { Rails.root.join(Stevensed::Sis::CONTRACT_PATH) }
  let(:vectors) { JSON.parse(contract.join('hmac-vectors.json').read) }

  around do |example|
    with_env(Stevensed::Sis::SECRET_ENV => secret) { example.run }
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
  end

  def frm105(version: '5.0', effective: nil)
    stevensed_form_template(account:, author: staff, external_id: "FRM-105-M_v#{version}", roles: %w[Parent],
                            effective:,
                            fields: [['Parent', 'text', '1. Legal name'], ['Parent', 'radio', '3. Court orders']])
  end

  def frm106(key: 'FRM-106-M', version: '7.0')
    stevensed_form_template(account:, author: staff, external_id: "#{key}_v#{version}", roles: %w[Parent Student],
                            fields: [['Parent', 'text', '1. Student legal name'], ['Student', 'text', '2. Initials']])
  end

  def frm201(key: 'FRM-201-M')
    stevensed_form_template(account:, author: staff, external_id: "#{key}_v6.0", roles: ['Payer 1', 'StevensED'],
                            fields: [['Payer 1', 'text', '3. Payer name'],
                                     ['StevensED', 'text', '1. Student legal name'],
                                     ['StevensED', 'text', '1. Academic term'],
                                     ['StevensED', 'text', 'StevensED — Printed name']])
  end

  def signed_headers(method, path, body = '', key: secret, at: Time.current)
    ts = at.to_i.to_s

    { 'X-StevensED-Timestamp' => ts, 'Content-Type' => 'application/json',
      'X-StevensED-Signature' => Stevensed::Sis.signature(key, Stevensed::Sis.request_message(ts, method, path, body)) }
  end

  def post_signed(path, body = '{}', **)
    post path, params: body, headers: signed_headers('POST', path, body, **)
  end

  def example_body(name = 'request.json')
    contract.join('examples', name).read
  end

  def request_body(**overrides)
    JSON.parse(example_body).merge(overrides.stringify_keys).to_json
  end

  describe 'signature' do
    let(:body) { example_body }

    it 'refuses every route without a signature' do
      %w[requests requests/lookup submitters/1/embed submitters/1/email submissions/1/void
         submissions/1/withdraw-access].each do |path|
        post "/stevensed/sis/#{path}", params: '{}', headers: { 'Content-Type' => 'application/json' }
        expect(response).to have_http_status(:unauthorized), path
      end

      get '/stevensed/sis/events'
      expect(response).to have_http_status(:unauthorized)
    end

    it 'refuses an unsigned, wrongly signed, or stale request, and answers 503 without a secret' do
      post '/stevensed/sis/requests', params: body, headers: { 'Content-Type' => 'application/json' }
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body['error']).to eq('bad_signature')

      post_signed('/stevensed/sis/requests', body, key: 'wrong')
      expect(response.parsed_body['error']).to eq('bad_signature')

      post_signed('/stevensed/sis/requests', body, at: 301.seconds.ago)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body['error']).to eq('stale_timestamp')

      signed = signed_headers('POST', '/stevensed/sis/requests', body)
      post '/stevensed/sis/requests', params: body.sub('Test Parent', 'Someone Else'), headers: signed
      expect(response.parsed_body['error']).to eq('bad_signature')

      with_env(Stevensed::Sis::SECRET_ENV => '') do
        post_signed('/stevensed/sis/requests', body)
        expect(response).to have_http_status(:service_unavailable)
      end

      expect(Submission.count).to eq(0)
    end

    it 'accepts the contract vector exactly as signed' do
      v = vectors['vectors'].find { |e| e['name'] == 'request POST' }

      travel_to(Time.zone.at(v['timestamp'].to_i)) do
        frm105
        frm106

        with_env(Stevensed::Sis::SECRET_ENV => vectors['secret']) do
          post v['path'], params: v['body'], headers: { 'Content-Type' => 'application/json',
                                                        'X-StevensED-Timestamp' => v['timestamp'],
                                                        'X-StevensED-Signature' => v['header'] }
        end
      end

      expect(response).to have_http_status(:created)
      expect(response.parsed_body['forms'].pluck('form_key')).to eq(%w[FRM-105-M FRM-106-M])
    end
  end

  describe 'POST /stevensed/sis/requests' do
    let!(:frm105_template) { frm105 }

    before { frm106 }

    it 'accepts examples/request.json and answers per schemas/request-response.schema.json' do
      expect { post_signed('/stevensed/sis/requests', example_body) }.to change(Submission, :count).by(2)

      expect(response).to have_http_status(:created)
      answer = response.parsed_body
      expect(answer.keys).to contain_exactly('request_id', 'repeated', 'forms')
      expect(answer).to include('request_id' => 'sisreq_01JF3K9W2M7Q', 'repeated' => false)

      answer['forms'].each do |form|
        expect(form.keys).to contain_exactly('form_key', 'form_version', 'submission_id', 'template_id',
                                             'document_id', 'submitters')
        form['submitters'].each do |s|
          expect(s.keys).to contain_exactly('submitter_id', 'role', 'person_id', 'invitation', 'sent_at')
          expect(s).to include('invitation' => 'none', 'sent_at' => nil)
        end
      end

      first, second = answer['forms']
      expect(first).to include('form_key' => 'FRM-105-M', 'form_version' => '5.0',
                               'template_id' => frm105_template.id)
      expect(second['submitters'].map { |s| s.values_at('role', 'person_id') })
        .to eq([%w[Parent P0002002], %w[Student S0001001]])

      submissions = Submission.where(id: answer['forms'].pluck('submission_id')).to_a
      expect(response.body).not_to include('/s/')
      submissions.flat_map(&:submitters).each { |s| expect(response.body).not_to include(s.slug) }
    end

    it 'puts the links and the age band on every submitter, sends no email for embed, and keeps the order' do
      post_signed('/stevensed/sis/requests', example_body)

      submission = Submission.find(response.parsed_body['forms'].second['submission_id'])
      parent, student = submission.submitters.sort_by(&:id)

      expect(submission.submitters_order).to eq('preserved')
      expect(submission.template_submitters.pluck('name')).to eq(%w[Parent Student])
      expect(parent.metadata).to include('stevensed_sis' => true, 'stevensed_student_id' => 'S0001001',
                                         'stevensed_household_id' => 'H000123',
                                         'stevensed_request_id' => 'sisreq_01JF3K9W2M7Q',
                                         'stevensed_student_age' => 'under_18', 'stevensed_person_id' => 'P0002002')
      expect(student.metadata['stevensed_person_id']).to eq('S0001001')
      expect(parent.email).to eq('parent@example.org')
      expect(submission.submitters.map { |s| s.preferences['send_email'] }).to all(be(false))
      expect(submission.expire_at).to eq(Time.zone.parse('2027-08-31T23:59:59-06:00'))
      expect(SendSubmitterInvitationEmailJob.jobs).to be_empty
    end

    it 'prefills the example "1. Legal name", and leaves out a value that names no field of the signers' do
      post_signed('/stevensed/sis/requests', example_body)

      submission = Submission.find(response.parsed_body['forms'].first['submission_id'])
      parent = submission.submitters.first
      expect(parent.preferences['default_values'].presence || parent.values)
        .to eq(field_uuid(frm105_template, '1. Legal name') => 'Test Student')

      body = JSON.parse(example_body)
      body['request_id'] = 'sisreq_PREFILL00001'
      body['forms'][0]['values'] = { '1. Student legal name' => 'Test Student' }
      post_signed('/stevensed/sis/requests', body.to_json)

      submission = Submission.find(response.parsed_body['forms'].first['submission_id'])
      parent = submission.submitters.first
      expect(parent.preferences['default_values'].presence || parent.values).to be_blank
    end

    it 'adds the StevensED role last with stevensed_values, and emails the first signer for delivery "email"' do
      template = frm201
      body = JSON.parse(example_body('request-term.json')).merge('delivery' => 'email')

      post_signed('/stevensed/sis/requests', body.to_json)

      expect(response).to have_http_status(:created)
      submission = Submission.find(response.parsed_body['forms'].first['submission_id'])
      payer, office = submission.submitters.sort_by(&:id)

      expect(response.parsed_body['forms'].first['submitters'].pluck('role')).to eq(['Payer 1', 'StevensED'])
      expect(submission.template_submitters.pluck('name')).to eq(['Payer 1', 'StevensED'])
      expect(office.email).to eq(staff.email)
      expect(office.metadata).to include('stevensed_sis' => true)
      expect(office.metadata).not_to have_key('stevensed_person_id')
      expect(office.preferences['default_values'].presence || office.values)
        .to include(field_uuid(template, '1. Student legal name') => 'Test Student',
                    field_uuid(template, '1. Academic term') => 'Spring 2027')
      expect(payer.preferences['send_email']).to be(true)
      expect(SendSubmitterInvitationEmailJob.jobs.pluck('args').flatten.pluck('submitter_id')).to eq([payer.id])
    end

    it 'closes only outstanding family links when a registration changes', sidekiq: :fake do
      post_signed('/stevensed/sis/requests', request_body(step: 'term-registration'))
      answer = response.parsed_body
      form = Submission.find(answer['forms'].second['submission_id'])
      parent, student = form.submitters.sort_by(&:id)
      parent.update!(completed_at: Time.current)
      signed_at = parent.reload.completed_at
      post_signed("/stevensed/sis/submissions/#{form.id}/void")
      expect(response.parsed_body['error']).to eq('already_signed')
      body = { request_id: answer['request_id'], cause: 'registration' }
      post_signed("/stevensed/sis/submissions/#{form.id}/withdraw-access", body.to_json)
      expect(response).to have_http_status(:ok)
      expect(form.reload.archived_at).to be_present
      expect(parent.reload.completed_at).to eq(signed_at)
      expect { Stevensed::Sis.lock_for_signature!(student) }.to raise_error(Submitters::SubmitValues::ValidationError)
    end

    it 'closes the remaining links only for the original request and keeps the first signature', sidekiq: :fake do
      post_signed('/stevensed/sis/requests', request_body(delivery: 'email'))
      answer = response.parsed_body
      form = Submission.find(answer['forms'].second['submission_id'])
      parent, student = form.submitters.sort_by(&:id)
      path = "/stevensed/sis/submissions/#{form.id}/withdraw-access"
      body = { request_id: answer['request_id'], cause: 'restriction' }

      post_signed(path, body.to_json)
      expect(response.parsed_body['error']).to eq('not_partial')
      parent.update!(completed_at: Time.current)
      signed_at = parent.reload.completed_at
      post_signed(path, body.merge(cause: 'other').to_json)
      expect(response).to have_http_status(:bad_request)
      post_signed(path, body.merge(request_id: 'sisreq_anotherrequest').to_json)
      expect(response).to have_http_status(:conflict)
      post_signed("/stevensed/sis/submissions/#{form.id}/void", body.to_json)
      expect(response.parsed_body['error']).to eq('already_signed')
      expect(form.reload.archived_at).to be_nil

      2.times do
        post_signed(path, body.to_json)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include('request_id' => answer['request_id'], 'submission_id' => form.id,
                                                'archived_at' => form.reload.archived_at.utc.iso8601)
      end
      expect(form.submission_events.where(event_type: 'stevensed_archived').count).to eq(1)
      expect(parent.reload.completed_at).to eq(signed_at)
      event = StevensedSisEvent.find("agr_#{form.id}_archived")
      expect(event.payload['signers'].first['completed_at']).to eq(signed_at.utc.iso8601)
      expect { Stevensed::SisLifecycle.prepare_restore!(form) }.to raise_error(Stevensed::SisLifecycle::Refused)
      expect { Stevensed::Sis.lock_for_signature!(student) }.to raise_error(Submitters::SubmitValues::ValidationError)
      post_signed("/stevensed/sis/submitters/#{student.id}/embed")
      expect(response.parsed_body['error']).to eq('not_signable')
      expect do
        job = SendSubmitterInvitationEmailJob.new
        job.perform('submitter_id' => student.id)
        job.perform('submitter_id' => student.id, 'reminder' => true)
      end.not_to(change { ActionMailer::Base.deliveries.size })
    end

    it 'schedules expiration only after the whole SIS request is stored', sidekiq: :fake do
      allow(ProcessSubmissionExpiredJob).to receive(:perform_at).and_wrap_original do |original, at, args|
        expect(StevensedSisRequest.exists?(request_id: JSON.parse(example_body)['request_id'])).to be(true)
        expect(Submission.find(args['submission_id']).expire_at).to eq(at)
        original.call(at, args)
      end
      post_signed('/stevensed/sis/requests', example_body)
      expect(response).to have_http_status(:created)
      expect(ProcessSubmissionExpiredJob).to have_received(:perform_at).twice
    end

    it 'recovers missed expirations once after a queue outage', sidekiq: :fake do
      body = request_body(expire_at: 1.hour.from_now.utc.iso8601)
      queue_down { post_signed('/stevensed/sis/requests', body) }
      expect(response).to have_http_status(:created)
      ids = response.parsed_body.fetch('forms').pluck('submission_id')
      expect(ProcessSubmissionExpiredJob.jobs).to be_empty
      StevensedSisSweepJob.new.perform
      expect(StevensedSisEvent.count).to eq(0)
      travel 70.minutes
      2.times { StevensedSisSweepJob.new.perform }
      ids.each { |id| ProcessSubmissionExpiredJob.new.perform('submission_id' => id) }
      expect(StevensedSisEvent.pluck(:id)).to match_array(ids.map { |id| "agr_#{id}_expired" })
    end

    it 'recovers owed invitations in order after a queue outage, including the second signer', sidekiq: :fake do
      body = request_body(delivery: 'email')
      queue_down { post_signed('/stevensed/sis/requests', body) }
      expect(response).to have_http_status(:created)
      stored = response.parsed_body
      signers = stored['forms'].flat_map { |form| form.fetch('submitters') }
      expect(signers.pluck('invitation')).to eq(%w[owed owed owed])
      first, parent, student = signers.pluck('submitter_id')
      expect(Submitter.where(id: [first, parent, student]).pluck(:sent_at)).to eq([nil, nil, nil])
      expect(SendSubmitterInvitationEmailJob.jobs).to be_empty

      travel 6.minutes
      2.times { StevensedSisSweepJob.new.perform }
      expect(SendSubmitterInvitationEmailJob.jobs.pluck('args').flatten.pluck('submitter_id'))
        .to contain_exactly(first, parent)
      # A duplicate wake-up and an early job for the next signer cannot send another invitation.
      job = SendSubmitterInvitationEmailJob.new
      expect do
        [first, first, student, parent].each { |id| job.perform('submitter_id' => id) }
      end.to change { ActionMailer::Base.deliveries.size }.by(2)

      post_signed('/stevensed/sis/requests', body)
      expect(response.parsed_body['repeated']).to be(true)
      states = response.parsed_body.fetch('forms').flat_map { |form| form.fetch('submitters') }
      expect(states.pluck('invitation')).to eq(%w[sent sent owed])
      expect(states.first['sent_at']).to eq(Submitter.find(first).sent_at.utc.iso8601)
      query = { request_id: stored['request_id'], body_sha256: Digest::SHA256.hexdigest(body) }
      post_signed('/stevensed/sis/requests/lookup', query.to_json)
      expect(response.parsed_body.fetch('forms').flat_map { |form| form.fetch('submitters') }).to eq(states)

      Submitter.find(parent).update!(completed_at: Time.current)
      travel 6.minutes
      StevensedSisSweepJob.new.perform
      expect(SendSubmitterInvitationEmailJob.jobs.last['args']).to eq([{ 'submitter_id' => student }])
    end

    context 'with an email invitation', sidekiq: :fake do
      let(:signer) do
        post_signed('/stevensed/sis/requests', request_body(delivery: 'email'))
        Submitter.find(response.parsed_body.dig('forms', 0, 'submitters', 0, 'submitter_id'))
      end
      let(:job) { SendSubmitterInvitationEmailJob.new }

      [Errno::ECONNREFUSED, SocketError, Net::SMTPFatalError, Net::SMTPAuthenticationError].each do |failure|
        it "retries after #{failure} without recording a send" do
          id = signer.id
          mail = instance_double(ActionMailer::MessageDelivery, message: Mail.new)
          allow(SubmitterMailer).to receive(:invitation_email).and_return(mail)
          allow(mail).to receive(:deliver_now!).and_raise(failure.new('Sample refusal'))

          expect { job.perform('submitter_id' => id) }.to raise_error(failure)
          expect(signer.reload.sis_invitation_state).to eq('owed')
          expect(signer.sis_invitation_sent_at).to be_nil
          expect(signer.submission_events.where(event_type: 'send_email')).to be_empty

          travel 6.minutes
          allow(SubmitterMailer).to receive(:invitation_email).and_call_original
          expect { 2.times { job.perform('submitter_id' => id) } }
            .to change { ActionMailer::Base.deliveries.size }.by(1)
          expect(signer.reload.sis_invitation_state).to eq('sent')
        end
      end

      it 'stops after four spaced failures, including duplicate jobs and a sweep the next day' do
        id = signer.id
        mail = instance_double(ActionMailer::MessageDelivery, message: Mail.new)
        allow(SubmitterMailer).to receive(:invitation_email).and_return(mail)
        allow(mail).to receive(:deliver_now!).and_raise(Net::SMTPFatalError.new('Sample refusal'))

        freeze_time do
          [5.minutes, 30.minutes, 2.hours].each do |delay|
            expect { job.perform('submitter_id' => id) }.to raise_error(Net::SMTPFatalError)
            expect(signer.reload.sis_invitation_retry_at).to eq(delay.from_now)
            travel(delay - 1.second)
            job.perform('submitter_id' => id)
            travel 1.second
            Stevensed::SisInvitations.sweep(limit: 100)
          end

          expect { job.perform('submitter_id' => id) }.to raise_error(Net::SMTPFatalError)
          expect(signer.reload).to have_attributes(sis_invitation_state: 'refused', sis_invitation_check_at: nil,
                                                   sis_invitation_failures: 4, sent_at: nil)
          travel 1.day
          Stevensed::SisInvitations.sweep(limit: 100)
          job.perform('submitter_id' => id)
          post_signed("/stevensed/sis/submitters/#{id}/email")
          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body['invitation']).to eq('refused')
          expect(mail).to have_received(:deliver_now!).exactly(4).times
        end

        sign_in(staff)
        allow(Accounts).to receive(:can_send_emails?).and_return(true)
        get submission_path(signer.submission)
        expect(response.body).to include('Invitation refused after four attempts. Check the address')
        post submitter_send_email_index_path(signer)
        expect(signer.reload.sis_invitation_state).to eq('refused')
        patch submitter_path(signer), params: { submitter: { email: "corrected-#{signer.email}" } }
        expect(signer.reload).to have_attributes(sis_invitation_state: 'owed', sis_invitation_failures: 0,
                                                 sis_invitation_retry_at: nil)
      end

      it 'records an accepted message even when the server disconnects during QUIT' do
        id = signer.id
        message = Mail.new
        mail = instance_double(ActionMailer::MessageDelivery, message:)
        allow(SubmitterMailer).to receive(:invitation_email).and_return(mail)
        allow(mail).to receive(:deliver_now!) do
          message.delivery_stage = :accepted
          raise EOFError
        end
        2.times { job.perform('submitter_id' => id) }
        expect(mail).to have_received(:deliver_now!).once
        expect(signer.reload.sis_invitation_state).to eq('sent')
      end

      it 'leaves a rendering error available to the sweep' do
        id = signer.id
        mail = instance_double(ActionMailer::MessageDelivery)
        allow(SubmitterMailer).to receive(:invitation_email).and_return(mail)
        allow(mail).to receive(:message).and_raise('Sample rendering error')
        expect { job.perform('submitter_id' => id) }.to raise_error('Sample rendering error')
        expect(signer.reload.sis_invitation_state).to eq('owed')
        travel 6.minutes
        expect { StevensedSisSweepJob.new.perform }
          .to change { SendSubmitterInvitationEmailJob.jobs.count { |j| j['args'].first['submitter_id'] == id } }.by(1)
      end

      it 'tracks the SMTP handoff only on the invitation, even if an interceptor replaces the transport' do
        message = Mail.new.extend(Stevensed::SisDelivery::Message)
        message.delivery_method(:smtp)
        session = message.delivery_method.send(:build_smtp_session)
        expect(message.delivery_stage).to eq(:connecting)
        expect(Mail.new.delivery_method(:smtp)).not_to be_a(Stevensed::SisDelivery::Transport)

        # Drive Net::SMTP through DATA entirely in memory, without opening a connection.
        socket = instance_double(Net::InternetMessageIO, io: StringIO.new)
        session.instance_variable_set(:@socket, socket)
        allow(socket).to receive(:writeline).with('DATA')
        allow(socket).to receive(:readline).and_return('354 Continue', '250 Accepted')
        allow(socket).to receive(:write_message_by_block) do |&write|
          output = StringIO.new
          write.call(output)
          expect(message.delivery_stage).to eq(:sending)
          expect(output.string).to eq('Sample invitation')
        end
        session.data('Sample invitation')
        expect(message.delivery_stage).to eq(:accepted)
      end

      it 'retries a disconnect before DATA but requires staff confirmation once the message may have arrived' do
        id = signer.id
        message = Mail.new
        mail = instance_double(ActionMailer::MessageDelivery, message:)
        allow(SubmitterMailer).to receive(:invitation_email).and_return(mail)
        stage = :connecting
        allow(mail).to receive(:deliver_now!) do
          message.delivery_stage = stage
          raise EOFError
        end
        expect { job.perform('submitter_id' => id) }.to raise_error(EOFError)
        expect(signer.reload.sis_invitation_state).to eq('owed')
        travel 6.minutes
        stage = :sending
        expect { job.perform('submitter_id' => id) }.to raise_error(EOFError)
        expect(signer.reload.sis_invitation_state).to eq('uncertain')
        link = signer.slug
        sign_in(staff)
        allow(Accounts).to receive(:can_send_emails?).and_return(true)
        get submission_path(signer.submission)
        form = Nokogiri::HTML(response.body).at_css("form[action='#{submitter_send_email_index_path(signer)}']")
        expect(form.text).to include('Send again')
        expect(form.at_css('[data-turbo-confirm]')['data-turbo-confirm']).to include('two copies of the same link')
        attempt = form.at_css('input[name="confirmed_attempt"]')['value']

        post submitter_send_email_index_path(signer)
        post submitter_send_email_index_path(signer), params: { confirmed_attempt: 'stale' }
        expect(signer.reload.sis_invitation_state).to eq('uncertain')
        expect do
          2.times { post submitter_send_email_index_path(signer), params: { confirmed_attempt: attempt } }
        end.to change { SendSubmitterInvitationEmailJob.jobs.size }.by(1)
        expect(signer.reload.sis_invitation_state).to eq('owed')
        expect(signer.slug).to eq(link)
      end

      it 'starts a fresh delivery only once when staff confirm Send again after four refusals' do
        signer.update!(sis_invitation_state: 'refused', sis_invitation_failures: 4, sis_invitation_check_at: nil)
        sign_in(staff)
        allow(Accounts).to receive(:can_send_emails?).and_return(true)
        get submission_path(signer.submission)
        form = Nokogiri::HTML(response.body).at_css("form[action='#{submitter_send_email_index_path(signer)}']")
        attempt = form.at_css('input[name="confirmed_attempt"]')['value']

        post submitter_send_email_index_path(signer)
        expect(signer.reload.sis_invitation_state).to eq('refused')
        expect do
          2.times { post submitter_send_email_index_path(signer), params: { confirmed_attempt: attempt } }
        end.to change { SendSubmitterInvitationEmailJob.jobs.size }.by(1)
        expect(signer.reload).to have_attributes(sis_invitation_state: 'owed', sis_invitation_failures: 0,
                                                 sis_invitation_retry_at: nil)
      end

      it 'preserves other SIS defaults when an API address correction supplies one field' do
        defaults = signer.preferences.fetch('default_values')
        expect(defaults).to include(field_uuid(frm105_template, '1. Legal name') => 'Test Student')
        headers = { 'x-auth-token': staff.access_token.token }
        params = { email: "corrected-#{signer.email}", values: { '3. Court orders' => 'No' } }
        put "/api/submitters/#{signer.id}", headers:, params:, as: :json

        expect(response).to have_http_status(:ok)
        expected = defaults.merge(field_uuid(frm105_template, '3. Court orders') => 'No')
        expect(signer.reload.preferences['default_values']).to eq(expected)
        expect(signer.values).to eq(expected)
      end

      it 'keeps an earlier signature file out of the corrected signing page' do
        signer.attachments.attach(io: StringIO.new('Sample signature'), filename: 'sample-signature.png')
        previous = signer.attachments.first.uuid
        signer.update!(values: signer.values.merge('sample' => previous))
        headers = { 'x-auth-token': staff.access_token.token }
        put "/api/submitters/#{signer.id}", headers:, params: { email: "corrected-#{signer.email}" }, as: :json
        expect(response).to have_http_status(:ok)

        signer.reload.submission_events.create!(event_type: 'accept_esign_consent')
        get submit_form_path(signer.slug)
        expect(response.body).to include('data-attachments=')
        expect(response.body).not_to include(previous)
        expect(response.body).not_to include('sample-signature.png')
      end

      %i[staff api].each do |route|
        it "separates the old consent, name and answers from a #{route} correction" do
          old_address = signer.email
          address = "corrected-#{old_address}"
          old = signer.submission_events.create!(event_type: 'accept_esign_consent')
          signer.submission_events.create!(event_type: 'stevensed_signed_as_official')
          signer.submission_events.create!(event_type: 'start_form') if route == :api
          original = signer.preferences['default_values'].to_h
          Stevensed::Consents.apply_name!(signer, Struct.new(:legal_name).new('Sample Signer'))
          signer.update!(values: signer.values.merge('sample' => 'Old answer'), opened_at: Time.current)
          expect(Stevensed::Consents.accepted?(signer)).to be(true)
          if route == :staff
            sign_in(staff)
            patch submitter_path(signer), params: { submitter: { email: address } }
          else
            put "/api/submitters/#{signer.id}", headers: { 'x-auth-token': staff.access_token.token },
                                                params: { email: address }, as: :json
          end

          expect(signer.reload).to have_attributes(email: address, values: original, opened_at: nil)
          expect(signer.metadata).not_to have_key('stevensed_legal_name')
          expect(signer.submission.template_fields.pluck('default_value')).not_to include('Sample Signer')
          expect(Stevensed::Consents.may_finish?(signer, nil)).to be(false)
          expect(Stevensed::Consents.signed_as_official?(signer)).to be(false)
          expect(Stevensed::SisInvitations.started?(signer)).to be(false)
          expect(signer.submission_events).to include(old)
          versions = signer.submitter_versions.to_a
          expect(Stevensed::SisInvitations.version_for(versions, old).email).to eq(old_address)
          current = signer.submission_events.create!(event_type: 'accept_esign_consent')
          expect(Stevensed::SisInvitations.version_for(versions, current)).to be_nil
          expect(Stevensed::Consents.may_finish?(signer, nil)).to be(true)
        end
      end

      it 'cannot use old consent to correct and complete in the same API request' do
        signer.submission_events.create!(event_type: 'accept_esign_consent')
        old_address = signer.email
        headers = { 'x-auth-token': staff.access_token.token }
        put "/api/submitters/#{signer.id}", headers:, params: { email: "corrected-#{old_address}", completed: true },
                                            as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(signer.reload).to have_attributes(email: old_address, completed_at: nil)
      end

      it 'invalidates outstanding reminders before scheduling the new set' do
        allow(Stevensed::Reminders).to receive(:durations).and_return([1.day])
        id = signer.id
        reminders = lambda do
          SendSubmitterInvitationEmailJob.jobs.pluck('args').flatten.select do |args|
            args['submitter_id'] == id && args['reminder']
          end
        end
        job.perform('submitter_id' => id)
        sign_in(staff)
        patch submitter_path(signer), params: { submitter: { email: "corrected-#{signer.email}" } }
        job.perform('submitter_id' => id)
        old, current = reminders.call
        expect(old.fetch('sis_version')).to eq(0)
        expect(current.fetch('sis_version')).to be_positive
        expect { job.perform(old) }.not_to(change { ActionMailer::Base.deliveries.size })
        expect { job.perform(current) }.to change { ActionMailer::Base.deliveries.size }.by(1)
      end

      it 'queues the corrected address immediately even within five minutes of acceptance' do
        id = signer.id
        job.perform('submitter_id' => id)
        old_link = signer.reload.slug
        address = "corrected-#{signer.email}"
        sign_in(staff)
        expect do
          patch submitter_path(signer), params: { submitter: { email: address }, send_email: '0' }
        end.to change { SendSubmitterInvitationEmailJob.jobs.size }.by(1)
        expect(flash[:notice]).to include('queued for the new address now')
        expect(signer.reload.sis_invitation_sent_at).to be_nil
        expect(signer.slug).not_to eq(old_link)
        expect { 2.times { job.perform('submitter_id' => id) } }.to change { ActionMailer::Base.deliveries.size }.by(1)
        expect(ActionMailer::Base.deliveries.last.to).to eq([address])
      end

      it 'saves a correction during an outage and tells staff when it will retry' do
        signer.update!(sis_invitation_state: 'uncertain')
        address = "corrected-#{signer.email}"
        sign_in(staff)
        queue_down { patch submitter_path(signer), params: { submitter: { email: address } } }
        expect(flash[:notice]).to include('five minutes')
        expect(signer.reload.sis_invitation_state).to eq('owed')
        expect(signer.email).to eq(address)
        travel 6.minutes
        StevensedSisSweepJob.new.perform
        job.perform('submitter_id' => signer.id)
        expect(ActionMailer::Base.deliveries.last.to).to eq([address])
      end

      it 'replaces the old link and queues a new invitation after an API correction' do
        id = signer.id
        job.perform('submitter_id' => id)
        address = "corrected-#{signer.email}"
        old_link = signer.reload.slug
        put "/api/submitters/#{id}", headers: { 'x-auth-token': staff.access_token.token },
                                     params: { email: address }, as: :json
        expect(response).to have_http_status(:ok)
        expect(signer.reload.slug).not_to eq(old_link)
        expect(signer.sis_invitation_state).to eq('owed')
        expect(signer.sis_invitation_sent_at).to be_nil
        job.perform('submitter_id' => id)
        expect(ActionMailer::Base.deliveries.last.to).to eq([address])
      end
    end

    it 'leaves a delivery uncertain when acceptance cannot be recorded', sidekiq: :fake do
      body = request_body(delivery: 'email')
      post_signed('/stevensed/sis/requests', body)
      id = response.parsed_body.dig('forms', 0, 'submitters', 0, 'submitter_id')
      signer = Submitter.find(id)
      job = SendSubmitterInvitationEmailJob.new
      allow(SubmissionEvent).to receive(:create!).and_call_original
      allow(SubmissionEvent).to receive(:create!).with(submitter: signer, event_type: 'send_email')
                                                .and_raise('Sample interruption')

      expect { job.perform('submitter_id' => id) }.to raise_error('Sample interruption')
      expect(signer.reload.sis_invitation_state).to eq('uncertain')
      expect(signer.sent_at).to be_nil
      travel 6.minutes
      expect do
        job.perform('submitter_id' => id)
        post_signed("/stevensed/sis/submitters/#{id}/email")
      end.not_to(change { ActionMailer::Base.deliveries.size })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include('invitation' => 'uncertain', 'sent_at' => nil)
      post_signed('/stevensed/sis/requests', body)
      expect(response.parsed_body.dig('forms', 0, 'submitters', 0, 'invitation')).to eq('uncertain')
    end

    it 'shows the StevensED Section 1 terms, read-only, to the Payer who signs first' do
      template = frm201
      post_signed('/stevensed/sis/requests', example_body('request-term.json'))

      submission = Submission.find(response.parsed_body['forms'].first['submission_id'])
      payer = submission.submitters.min_by(&:id)
      term_field = submission.template_fields.find { |f| f['name'] == '1. Academic term' }

      expect(term_field['readonly']).to be(true)
      expect(submission.template_fields.find { |f| f['name'] == 'StevensED — Printed name' }['readonly']).to be_nil
      expect(template.reload.fields.find { |f| f['name'] == '1. Academic term' }['readonly']).to be_nil

      get "/s/#{payer.slug}"

      expect(response).to have_http_status(:ok)
      # Drawn on the page as a value of another signer's field, not as an input of the Payer's own.
      expect(response.body).to match(%r{<field-value[^>]*>(?:(?!</field-value>).)*>Spring 2027<}m)
    end

    it 'returns the first answer for a repeat, and refuses the same request_id with a different body' do
      post_signed('/stevensed/sis/requests', example_body)
      first = response.parsed_body

      expect { post_signed('/stevensed/sis/requests', example_body) }.not_to change(Submission, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(first.merge('repeated' => true))

      changed = request_body(household_id: 'H000999')
      expect { post_signed('/stevensed/sis/requests', changed) }.not_to change(Submission, :count)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body['error']).to eq('request_conflict')
    end

    it 'refuses a body that does not match the schema' do
      post_signed('/stevensed/sis/requests', request_body(request_id: 'req_1'))
      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body['error']).to eq('invalid_request')

      post_signed('/stevensed/sis/requests', request_body(delivery: 'fax'))
      expect(response.parsed_body['message']).to include('delivery')

      post_signed('/stevensed/sis/requests', 'not json')
      expect(response).to have_http_status(:bad_request)
    end

    describe 'refusals' do
      def refusal(body)
        expect { post_signed('/stevensed/sis/requests', body) }.not_to change(Submission, :count)
        expect(response).to have_http_status(:unprocessable_content)

        response.parsed_body
      end

      def one_form(form_key:, version:, age: 14, role: 'Parent')
        request_body(student: { 'sis_id' => 'S0001001', 'name' => 'Test Student', 'birth_date' => nil, 'age' => age },
                     forms: [{ 'form_key' => form_key, 'version' => version,
                               'signers' => [{ 'role' => role, 'person_id' => 'P1', 'name' => 'Test Parent',
                                               'email' => 'parent@example.org' }] }])
      end

      it 'unknown_version' do
        expect(refusal(one_form(form_key: 'FRM-105-M', version: '9.0'))).to include('error' => 'unknown_version',
                                                                                    'form_index' => 0)
      end

      it 'archived_template' do
        frm105(version: '4.0').update!(archived_at: Time.current)

        expect(refusal(one_form(form_key: 'FRM-105-M', version: '4.0'))['error']).to eq('archived_template')
      end

      it 'not_issuable: a future version that a newer future version replaced; the newest future one is issuable' do
        frm105(version: '5.1', effective: 1.month.from_now.to_date)
        frm105(version: '5.2', effective: 2.months.from_now.to_date)

        expect(refusal(one_form(form_key: 'FRM-105-M', version: '5.1'))['error']).to eq('not_issuable')

        post_signed('/stevensed/sis/requests', one_form(form_key: 'FRM-105-M', version: '5.2'))
        expect(response).to have_http_status(:created)
      end

      it 'wrong_band, with a -M form allowed under 13 only when the form has no -U13 version' do
        frm106(key: 'FRM-106-U13', version: '7.0')
        stevensed_form_template(account:, author: staff, external_id: 'FRM-105-A_v5.0', roles: %w[Parent],
                                fields: [['Parent', 'text', '1. Legal name']])

        expect(refusal(one_form(form_key: 'FRM-105-A', version: '5.0'))['error']).to eq('wrong_band')
        expect(refusal(one_form(form_key: 'FRM-106-M', version: '7.0', age: 10))['error']).to eq('wrong_band')
        expect(refusal(one_form(form_key: 'FRM-106-U13', version: '7.0', age: 13))['error']).to eq('wrong_band')
        expect(refusal(one_form(form_key: 'FRM-105-M', version: '5.0', age: 18))['error']).to eq('wrong_band')

        post_signed('/stevensed/sis/requests', one_form(form_key: 'FRM-105-M', version: '5.0', age: 10))
        expect(response).to have_http_status(:created)
      end

      it 'unknown_role, including the StevensED role and a role named twice' do
        frm201

        expect(refusal(one_form(form_key: 'FRM-105-M', version: '5.0', role: 'Teacher'))['error'])
          .to eq('unknown_role')
        expect(refusal(one_form(form_key: 'FRM-201-M', version: '6.0', role: 'StevensED'))['error'])
          .to eq('unknown_role')

        twice = JSON.parse(example_body)
        twice['forms'][1]['signers'][1]['role'] = 'Parent'
        expect(refusal(twice.to_json)['error']).to eq('unknown_role')
      end

      it 'unknown_role: a student under 18 in a parent or Payer role; an adult student may be the Payer' do
        frm201
        frm201(key: 'FRM-201-A')
        signer = { 'role' => 'Payer 1', 'person_id' => 'S0001001', 'name' => 'Test Student',
                   'email' => 'student@example.org' }
        body = JSON.parse(one_form(form_key: 'FRM-201-M', version: '6.0', role: 'Payer 1'))
        body['forms'][0]['signers'] = [signer]

        expect(refusal(body.to_json)).to include('error' => 'unknown_role', 'message' => /under 18/)

        body['student']['age'] = 18
        body['forms'][0]['form_key'] = 'FRM-201-A'
        post_signed('/stevensed/sis/requests', body.to_json)
        expect(response).to have_http_status(:created)
      end

      it 'missing_role: a role left out that has required fields, except in a co-parent invitation' do
        template = Template.find_by!(external_id: 'FRM-106-M_v7.0')
        parent, student = template.submitters.pluck('uuid')
        require_fields = lambda do |uuid|
          template.update!(fields: template.fields.map { |f| f.merge('required' => f['submitter_uuid'] == uuid) })
        end
        body = one_form(form_key: 'FRM-106-M', version: '7.0')

        require_fields.call(student)
        expect(refusal(body)).to include('error' => 'missing_role', 'message' => /Student/)

        invite = JSON.parse(body).merge('step' => 'co-parent-invite', 'request_id' => 'sisreq_coparentinvite01')
        post_signed('/stevensed/sis/requests', invite.to_json)
        expect(response).to have_http_status(:created)

        require_fields.call(parent)
        post_signed('/stevensed/sis/requests', body)
        expect(response).to have_http_status(:created)
      end

      it 'checks every form before creating any' do
        body = JSON.parse(example_body)
        body['forms'][1]['version'] = '9.9'

        expect(refusal(body.to_json)).to include('error' => 'unknown_version', 'form_index' => 1,
                                                 'form_key' => 'FRM-106-M')
        expect(StevensedSisRequest.count).to eq(0)
      end
    end
  end

  describe 'POST /stevensed/sis/requests/lookup' do
    let(:path) { '/stevensed/sis/requests/lookup' }
    let(:id) { JSON.parse(example_body).fetch('request_id') }
    let(:query) { { 'request_id' => id, 'body_sha256' => Digest::SHA256.hexdigest(example_body) } }

    it 'gives a distinct absence answer without creating a request, planning forms, or sending anything' do
      allow(Stevensed::SisRequests).to receive(:plan).and_call_original
      allow(Stevensed::SisRequests).to receive(:after_commit!).and_call_original
      expect { post_signed(path, query.to_json) }.not_to change(StevensedSisRequest, :count)
      expect(Stevensed::SisRequests).not_to have_received(:plan)
      expect(Stevensed::SisRequests).not_to have_received(:after_commit!)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(query.merge('status' => 'absent'))
      expect(response.headers['Cache-Control']).to include('no-store')
    end

    it 'closes an unanswered ID to late creation, even if the retirement answer was lost' do
      retire = '/stevensed/sis/requests/retire'
      post retire, params: query.to_json, headers: signed_headers('POST', path, query.to_json)
      expect(response).to have_http_status(:unauthorized)
      expect(StevensedSisRequest.count).to eq(0)
      2.times do
        post_signed(retire, query.to_json)
        expect(response.parsed_body).to eq(query.merge('status' => 'retired'))
      end
      expect(StevensedSisRequest.sole.response).to eq('status' => 'retired')
      post_signed(path, query.to_json)
      expect(response.parsed_body).to eq(query.merge('status' => 'retired'))
      post_signed(retire, query.merge('body_sha256' => Digest::SHA256.hexdigest('different')).to_json)
      expect(response).to have_http_status(:conflict)
      expect { post_signed('/stevensed/sis/requests', example_body) }.not_to change(Submission, :count)
      expect(response).to have_http_status(:conflict)
    end

    it 'refuses invalid lookups and a signature meant for creation' do
      [query.except('request_id'), query.merge('body_sha256' => 'bad'), query.merge('extra' => true)].each do |bad|
        post_signed(path, bad.to_json)
        expect(response).to have_http_status(:bad_request)
      end
      post path, params: query.to_json, headers: signed_headers('POST', '/stevensed/sis/requests', query.to_json)
      expect(response).to have_http_status(:unauthorized)
    end

    it 'treats a concurrent save as unknown on lookup and blocks a second creation for that ID' do
      other = PG.connect(ActiveRecord::Base.connection.raw_connection.conninfo_hash.compact)
      key = Digest::SHA256.digest("stevensed-sis-request:#{id}").unpack1('q>')
      other.exec('BEGIN')
      other.exec_params('SELECT pg_advisory_xact_lock($1::bigint)', [key])

      post_signed(path, query.to_json)
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body['error']).to eq('request_pending')
      post_signed('/stevensed/sis/requests/retire', query.to_json)
      expect(response).to have_http_status(:service_unavailable)
      post_signed('/stevensed/sis/requests', example_body)
      expect(response).to have_http_status(:service_unavailable)
      expect(StevensedSisRequest.count).to eq(0)

      other.exec('ROLLBACK')
      post_signed(path, query.to_json)
      expect(response.parsed_body).to eq(query.merge('status' => 'absent'))
    ensure
      other&.close
    end

    context 'when the answer is stored' do
      before do
        frm105
        frm106
        post_signed('/stevensed/sis/requests', example_body)
      end

      it 'refuses retirement once creation won and leaves the original receipt recoverable' do
        stored = StevensedSisRequest.find_by!(request_id: id)
        expect { post_signed('/stevensed/sis/requests/retire', query.to_json) }
          .not_to(change { stored.reload.attributes })
        expect(response).to have_http_status(:conflict)
        post_signed(path, query.to_json)
        expect(response.parsed_body['status']).to eq('found')
      end

      it 'recovers only task fields without changing the record or inviting anyone' do
        expect(response).to have_http_status(:created)
        forms = response.parsed_body.fetch('forms').map { |form| form.except('template_id') }
        stored = StevensedSisRequest.find_by!(request_id: id)
        allow(Stevensed::SisRequests).to receive(:after_commit!).and_call_original
        expect { post_signed(path, query.to_json) }.not_to(change { stored.reload.attributes })
        expect(Stevensed::SisRequests).not_to have_received(:after_commit!)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq(query.merge('status' => 'found', 'forms' => forms))
      end

      it 'does not attribute an older unbound answer to the current credential' do
        StevensedSisRequest.find_by!(request_id: id).update!(credential_tag: nil)
        post_signed(path, query.to_json)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body.keys).to contain_exactly('error', 'message')
      end

      it 'refuses a different body even when only whitespace changed' do
        post_signed(path, query.merge('body_sha256' => Digest::SHA256.hexdigest("#{example_body} ")).to_json)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body.keys).to contain_exactly('error', 'message')
      end

      it 'does not disclose an earlier answer when the credential changes, even on a creation retry' do
        replacement = SecureRandom.hex
        with_env(Stevensed::Sis::SECRET_ENV => replacement) do
          post_signed(path, query.to_json, key: replacement)
          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body.keys).to contain_exactly('error', 'message')
          post_signed('/stevensed/sis/requests', example_body, key: replacement)
          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body.keys).to contain_exactly('error', 'message')
        end
      end
    end
  end

  describe 'submitter and submission endpoints' do
    let!(:template) { frm201 }
    let(:answer) do
      frm105
      frm106
      post_signed('/stevensed/sis/requests', example_body('request-term.json'))
      response.parsed_body['forms'].first
    end
    let(:payer) { Submitter.find(answer['submitters'].first['submitter_id']) }
    let(:office) { Submitter.find(answer['submitters'].last['submitter_id']) }

    it 'embed: the signing URL of one family signer, valid for five minutes' do
      freeze_time do
        post_signed("/stevensed/sis/submitters/#{payer.id}/embed")

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body['embed_url']).to end_with("/s/#{payer.slug}")
        expect(response.parsed_body['expires_at']).to eq(5.minutes.from_now.utc.iso8601)
      end
    end

    it 'embed: never for the StevensED slot, a signer not created by the SIS, or a finished signer' do
      post_signed("/stevensed/sis/submitters/#{office.id}/embed")
      expect(response).to have_http_status(:unprocessable_content)

      other = create(:submission, template:, created_by_user: staff)
      outsider = create(:submitter, submission: other, account:, uuid: template.submitters.first['uuid'])
      post_signed("/stevensed/sis/submitters/#{outsider.id}/embed")
      expect(response).to have_http_status(:not_found)

      payer.update!(completed_at: Time.current)
      post_signed("/stevensed/sis/submitters/#{payer.id}/embed")
      expect(response.parsed_body['error']).to eq('not_signable')
    end

    it 'email: sends the normal invitation to a signer created for embed', sidekiq: :inline do
      expect(payer.preferences['send_email']).to be(false)

      expect { post_signed("/stevensed/sis/submitters/#{payer.id}/email") }
        .to change { ActionMailer::Base.deliveries.count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['submitter_id']).to eq(payer.id)
      expect(response.parsed_body['sent_at']).to be_present
      expect(ActionMailer::Base.deliveries.last.to).to eq(['parent@example.org'])
      expect(payer.reload.sent_at).to be_present
    end

    it 'limits invitation retries to one per signer in five minutes, measured from acceptance', sidekiq: :fake do
      path = "/stevensed/sis/submitters/#{payer.id}/email"
      2.times { post_signed(path) }
      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body).to include('invitation' => 'owed', 'sent_at' => nil)
      expect(SendSubmitterInvitationEmailJob.jobs.size).to eq(1)
      travel 6.minutes
      SendSubmitterInvitationEmailJob.new.perform('submitter_id' => payer.id)
      sent = payer.reload.sent_at
      expect(sent).to be_present
      travel 4.minutes
      post_signed(path)
      expect(response.parsed_body).to include('invitation' => 'sent', 'sent_at' => sent.utc.iso8601)
      expect(SendSubmitterInvitationEmailJob.jobs.size).to eq(1)
      travel 1.minute
      post_signed(path)
      expect(response.parsed_body).to include('invitation' => 'owed', 'sent_at' => sent.utc.iso8601)
      expect(SendSubmitterInvitationEmailJob.jobs.size).to eq(2)
    end

    it 'void: archives the submission with the reason, once' do
      submission = Submission.find(answer['submission_id'])

      post_signed("/stevensed/sis/submissions/#{submission.id}/void", { reason: 'Replaced by a new request.' }.to_json)

      expect(response).to have_http_status(:ok)
      expect(submission.reload.archived_at).to be_present
      expect(response.parsed_body).to eq('submission_id' => submission.id,
                                         'archived_at' => submission.archived_at.utc.iso8601)
      expect(Stevensed::Records.archive_info(submission)).to include('kind' => 'sis',
                                                                     'note' => 'Replaced by a new request.')
      expect(submission.submission_events.where(event_type: 'stevensed_archived').count).to eq(1)

      post_signed("/stevensed/sis/submissions/#{submission.id}/void", { reason: 'again' }.to_json)
      expect(response.parsed_body['archived_at']).to eq(submission.archived_at.utc.iso8601)
      expect(submission.submission_events.where(event_type: 'stevensed_archived').count).to eq(1)

      post_signed("/stevensed/sis/submitters/#{payer.id}/embed")
      expect(response.parsed_body['error']).to eq('not_signable')
    end

    it 'void: refuses a form that a family signer has signed' do
      submission = Submission.find(answer['submission_id'])
      payer.update!(completed_at: Time.current)

      post_signed("/stevensed/sis/submissions/#{submission.id}/void", { reason: 'Too late.' }.to_json)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to eq('already_signed')
      expect(submission.reload.archived_at).to be_nil
      expect(StevensedSisEvent.count).to eq(0)
    end

    it 'keeps a family signature when only a staff signature remains' do
      payer.update!(completed_at: Time.current)
      body = { request_id: JSON.parse(example_body('request-term.json'))['request_id'], cause: 'payer' }
      post_signed("/stevensed/sis/submissions/#{payer.submission_id}/withdraw-access", body.to_json)
      expect(response.parsed_body['error']).to eq('not_partial')
      expect(payer.submission.reload.archived_at).to be_nil
    end

    it 'void: withdraws a form that only StevensED has signed' do
      submission = Submission.find(answer['submission_id'])
      office.update!(completed_at: Time.current)

      post_signed("/stevensed/sis/submissions/#{submission.id}/void", { reason: 'Wrong amount.' }.to_json)

      expect(response).to have_http_status(:ok)
      expect(submission.reload.archived_at).to be_present
    end

    it 'void: staff can still withdraw a partly signed form in Agreements, and a later void answers as before' do
      submission = Submission.find(answer['submission_id'])
      payer.update!(completed_at: Time.current)

      sign_in(staff)
      delete submission_path(submission), params: { archive_reason: 'duplicate' }

      expect(submission.reload.archived_at).to be_present
      expect(StevensedSisEvent.find("agr_#{submission.id}_archived").payload['archived']['by']).to eq('staff')

      post_signed("/stevensed/sis/submissions/#{submission.id}/void", { reason: 'again' }.to_json)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['archived_at']).to eq(submission.archived_at.utc.iso8601)
    end

    it 'keeps the SIS request metadata and requires consent even after an API update' do
      original = payer.metadata
      headers = { 'x-auth-token': staff.access_token.token }
      path = "/api/submitters/#{payer.id}"

      put path, headers:, params: { metadata: { sample: 'updated' } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(payer.reload.metadata).to eq(original)

      put path, headers:, params: { completed: true }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['error']).to eq(Stevensed::Consents::SIGNER_MUST_FINISH)
      expect(payer.reload.completed_at).to be_nil
    end

    it 'a withdrawn form is not finished through the API' do
      Stevensed::Records.archive_by_staff!(payer.submission, user: staff, reason: 'duplicate')
      allow(Stevensed::Consents).to receive(:may_be_finished_for?).and_return(true)

      put "/api/submitters/#{payer.id}", headers: { 'x-auth-token': staff.access_token.token },
                                         params: { completed: true }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(payer.reload.completed_at).to be_nil
    end

    it 'keeps the signer the SIS named: no delegation, even when the account allows it' do
      expect(Stevensed::Delegation.allowed?(payer, account_default: true)).to be(false)
    end
  end
end
