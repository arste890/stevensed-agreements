# frozen_string_literal: true

describe 'StevensED SIS events' do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org') }
  let(:secret) { 'test-sis-secret' }
  let(:frm105) do
    stevensed_form_template(account:, author: staff, external_id: 'FRM-105-M_v5.0', roles: %w[Parent],
                            fields: [['Parent', 'text', '1. Legal name'], ['Parent', 'radio', '3. Court orders']])
  end

  around do |example|
    with_env(Stevensed::Sis::SECRET_ENV => secret,
             Stevensed::SisEvents::URL_ENV => 'https://sis.test/events',
             Stevensed::SisEvents::SECRET_ENV => 'test-events-secret') { example.run }
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
  end

  def get_signed(path, key: secret)
    get path, headers: sis_signed_headers('GET', path, key:)
  end

  def event_at(id, at)
    StevensedSisEvent.create!(id:, event_type: 'submission.expired', payload: { 'id' => id }, created_at: at)
  end

  describe 'GET /stevensed/sis/events' do
    it 'accepts the contract vector exactly as signed' do
      v = sis_vector('events GET with query')

      travel_to(Time.zone.at(v['timestamp'].to_i)) do
        with_env(Stevensed::Sis::SECRET_ENV => v['secret']) do
          get v['path'], headers: { 'X-StevensED-Timestamp' => v['timestamp'], 'X-StevensED-Signature' => v['header'] }
        end
      end

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('events' => [], 'more' => false, 'next_since' => 1_847_300_000)
    end

    it 'refuses an unsigned or stale request' do
      get '/stevensed/sis/events?since=0'
      expect(response).to have_http_status(:unauthorized)

      get '/stevensed/sis/events?since=0',
          headers: sis_signed_headers('GET', '/stevensed/sis/events?since=0', key: secret, at: 10.minutes.ago)
      expect(response.parsed_body['error']).to eq('stale_timestamp')
    end

    it 'pages oldest first, after since, without splitting a second' do
      base = Time.zone.at(1_700_000_000)
      event_at('agr_1_expired', base)
      event_at('agr_2_expired', base + 10.1)
      event_at('agr_3_expired', base + 10.2)
      event_at('agr_4_expired', base + 10.3)
      event_at('agr_5_expired', base + 20)

      get_signed("/stevensed/sis/events?since=#{base.to_i}&limit=2")
      first = response.parsed_body

      expect(first['events'].pluck('id')).to eq(%w[agr_2_expired agr_3_expired agr_4_expired])
      expect(first).to include('more' => true, 'next_since' => base.to_i + 10)

      get_signed("/stevensed/sis/events?since=#{first['next_since']}&limit=2")
      expect(response.parsed_body).to eq('events' => [{ 'id' => 'agr_5_expired' }], 'more' => false,
                                         'next_since' => base.to_i + 20)

      get_signed("/stevensed/sis/events?since=#{base.to_i + 20}")
      expect(response.parsed_body).to eq('events' => [], 'more' => false, 'next_since' => base.to_i + 20)
    end

    it 'holds back an event of the last seconds, so none is skipped' do
      event_at('agr_1_expired', 1.minute.ago)
      event_at('agr_2_expired', Time.current)

      get_signed('/stevensed/sis/events?since=0')

      expect(response.parsed_body['events'].pluck('id')).to eq(%w[agr_1_expired])
    end

    it 'serves every event, with no cap, across pages of 100' do
      base = Time.zone.at(1_700_000_000)
      250.times { |i| event_at("agr_#{i}_expired", base + i + 1) }

      since = base.to_i
      ids = []

      loop do
        get_signed("/stevensed/sis/events?since=#{since}&limit=100")
        ids += response.parsed_body['events'].pluck('id')
        since = response.parsed_body['next_since']
        break unless response.parsed_body['more']
      end

      expect(ids.size).to eq(250)
      expect(ids.uniq.size).to eq(250)
    end
  end

  describe 'hooks' do
    let(:submission) { sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first }

    before { frm105 }

    it 'records submitter.completed and submission.completed when the last signer completes' do
      parent = submission.submitters.first
      parent.update!(completed_at: Time.current,
                     values: { field_uuid(frm105, '3. Court orders') => 'There is no court order that limits either' })
      submission.update!(completed_at: parent.completed_at)

      # The documents and the audit trail are not what this checks.
      allow(Submissions::EnsureResultGenerated).to receive(:call)
      allow(Submissions::EnsureCombinedGenerated).to receive(:call)
      allow(Submissions::EnsureAuditGenerated).to receive(:call)

      ProcessSubmitterCompletionJob.new.perform('submitter_id' => parent.id, 'is_last' => true)

      events = StevensedSisEvent.order(:created_at).to_a
      expect(events.map(&:id)).to eq(["agr_#{submission.id}_submitter_#{parent.id}_completed",
                                      "agr_#{submission.id}_completed"])
      expect(events.last.payload['items']).to eq('court_order' => 'none')
      expect(StevensedSisEventJob.jobs.size).to eq(2)
    end

    it 'records submitter.declined with the role and reason' do
      parent = submission.submitters.first

      post submit_form_decline_index_path(parent.slug), params: { reason: 'Not now.' }

      event = StevensedSisEvent.find("agr_#{submission.id}_declined_#{parent.id}")
      expect(event.payload['declined']).to eq('role' => 'Parent', 'reason' => 'Not now.')
    end

    it 'records submission.archived by staff and by the SIS void' do
      sign_in(staff)
      delete submission_path(submission), params: { archive_reason: 'duplicate', archive_note: 'Sent twice' }

      event = StevensedSisEvent.find("agr_#{submission.id}_archived")
      expect(event.payload['archived']['by']).to eq('staff')
      expect(event.payload['submission']['archived_at']).to be_present

      other = sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first
      body = { reason: 'Replaced by a new request.' }.to_json
      path = "/stevensed/sis/submissions/#{other.id}/void"
      post path, params: body, headers: sis_signed_headers('POST', path, body, key: secret)

      expect(StevensedSisEvent.find("agr_#{other.id}_archived").payload['archived'])
        .to eq('by' => 'sis', 'reason' => 'Replaced by a new request.')
    end

    it 'records submission.archived when the API archives the submission' do
      delete "/api/submissions/#{submission.id}", headers: { 'x-auth-token': staff.access_token.token }

      expect(StevensedSisEvent.find("agr_#{submission.id}_archived").payload['archived']['by']).to eq('staff')
    end

    it 'archives and records an unsigned submission when a newer version replaces its form, and leaves a signed one' do
      signed = sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first
      signed.submitters.first.update!(completed_at: Time.current)
      submission

      Stevensed::SisEvents.archive_replaced!(frm105)

      event = StevensedSisEvent.sole
      expect(event.id).to eq("agr_#{submission.id}_archived")
      expect(event.payload['archived']['by']).to eq('policy-sync')
      expect(submission.reload.archived_at).to be_present
      expect(signed.reload.archived_at).to be_nil
    end

    context 'when staff manage a SIS form' do
      let(:api) { { headers: { 'x-auth-token': staff.access_token.token }, as: :json } }
      let(:path) { "/api/submissions/#{submission.id}" }

      before { sign_in(staff) }

      it 'records each archive and restore once even within a single second' do
        freeze_time do
          delete submission_path(submission), params: { archive_reason: 'duplicate' }
          put path, params: { archived: false }, **api
          expect(response).to have_http_status(:ok)
          expect(Stevensed::Records.archive_info(submission.reload)).to be_nil
          put path, params: { archived: false }, **api
          delete path, **api
          delete path, **api
          post submission_unarchive_index_path(submission)
        end

        prefix = "agr_#{submission.id}"
        expect(StevensedSisEvent.pluck(:id)).to contain_exactly(
          "#{prefix}_archived", "#{prefix}_restored_1", "#{prefix}_archived_1", "#{prefix}_restored_2"
        )
        expect(StevensedSisEvent.find("#{prefix}_restored_2").payload)
          .to include('type' => 'submission.restored', 'cycle' => 2)
        expect(submission.reload.archived_at).to be_nil
      end

      %i[active archived].each do |state|
        it "keeps a withdrawal final when the form was #{state} at the time" do
          delete path, **api if state == :archived
          void_path = "/stevensed/sis/submissions/#{submission.id}/void"
          post void_path, params: '{}', headers: sis_signed_headers('POST', void_path, '{}', key: secret)
          expect(response).to have_http_status(:ok)
          delete submission_path(submission), params: { archive_reason: 'duplicate' }
          post submission_unarchive_index_path(submission)
          expect(flash[:alert]).to include('Send a new form from the SIS')
          put path, params: { archived: false }, **api
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body['error']).to include('Send a new form from the SIS')
          expect(submission.reload.archived_at).to be_present
          expect(StevensedSisEvent.pluck(:event_type)).to eq(['submission.archived'])
        end
      end

      it 'keeps a partly signed form closed when the template was archived' do
        fields = [['Parent', 'text', '1. Student legal name'], ['Student', 'text', '2. Initials']]
        stevensed_form_template(account:, author: staff, external_id: 'FRM-106-M_v7.0',
                                roles: %w[Parent Student], fields:)
        form = sis_submissions(sis_request(form_key: 'FRM-106-M', version: '7.0', roles: %w[Parent Student])).first
        form.submitters.first.update!(completed_at: Time.current)
        endpoint = "/api/submissions/#{form.id}"
        delete endpoint, **api
        form.template.update!(archived_at: Time.current)
        put endpoint, params: { archived: false }, **api
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body['error']).to include('The template is archived')
        expect(form.reload.archived_at).to be_present
        expect(StevensedSisEvent.exists?(id: "agr_#{form.id}_restored_1")).to be(false)
      end

      it 'restores a signed form without reopening its archived template' do
        submission.submitters.first.update!(completed_at: Time.current)
        submission.update!(completed_at: Time.current)
        delete path, **api
        frm105.update!(archived_at: Time.current)
        put path, params: { archived: false }, **api
        expect(response).to have_http_status(:ok)
        expect(submission.reload.archived_at).to be_nil
        expect(submission.completed_at).to be_present
        expect(frm105.reload.archived_at).to be_present
        expect(StevensedSisEvent.exists?(id: "agr_#{submission.id}_restored_1")).to be(true)
      end

      %i[signed held unsigned].each do |state|
        it "prevents both template removal routes from removing a #{state} SIS form" do
          form = submission
          form.submitters.first.update!(completed_at: Time.current) if state == :signed
          Stevensed::Retention.place_hold!(form, user: staff, note: 'Sample hold') if state == :held
          frm105.update!(archived_at: Time.current)
          delete "/api/templates/#{frm105.id}", params: { permanently: true }, **api
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body['error']).to include('has SIS forms')
          delete template_path(frm105), params: { permanently: true }
          expect(flash[:alert]).to include('has SIS forms')
          expect(frm105.reload.archived_at).to be_present
          expect(Submission.exists?(form.id)).to be(true)
        end
      end

      it 'keeps a form closed after its version was replaced' do
        submission
        Stevensed::SisEvents.archive_replaced!(frm105)
        post submission_unarchive_index_path(submission)
        expect(flash[:alert]).to include('Send a new form from the SIS')
        expect(submission.reload.archived_at).to be_present
      end

      it 'keeps the form archived when the restore event cannot be stored' do
        delete path, **api
        allow(StevensedSisEvent).to receive(:create!).and_raise(ActiveRecord::StatementInvalid)
        expect { Stevensed::Records.unarchive!(submission, user: staff) }.to raise_error(ActiveRecord::StatementInvalid)
        expect(submission.reload.archived_at).to be_present
      end

      it 'refuses removal of even a partial signature through either route' do
        submission.submitters.first.update!(completed_at: Time.current)
        delete path, params: { permanently: true }, **api
        expect(response).to have_http_status(:unprocessable_content)
        delete submission_path(submission), params: { permanently: true }
        expect(flash[:alert]).to include('cannot be removed')
        expect(Submission.exists?(submission.id)).to be(true)
        expect(StevensedSisEvent.count).to eq(0)
      end

      it 'keeps an unsigned record on hold' do
        Stevensed::Retention.place_hold!(submission, user: staff, note: 'Sample hold')
        delete path, params: { permanently: true }, **api
        expect(response).to have_http_status(:unprocessable_content)
        expect(Submission.exists?(submission.id)).to be(true)
        expect(StevensedSisEvent.count).to eq(0)
      end

      it 'leaves the removal and its event uncommitted if destruction fails' do
        allow(submission).to receive(:destroy!).and_raise(ActiveRecord::StatementInvalid)
        expect { Stevensed::SisLifecycle.remove!(submission) }.to raise_error(ActiveRecord::StatementInvalid)
        expect(Submission.exists?(submission.id)).to be(true)
        expect(StevensedSisEvent.count).to eq(0)
      end

      it 'stores only the request and submission identifiers for an unsigned removal' do
        id = submission.id
        request_id = Stevensed::SisEvents.meta(submission, Stevensed::Sis::REQUEST_ID_KEY)
        delete path, params: { permanently: true }, **api
        expect(response).to have_http_status(:ok)
        expect(Submission.exists?(id)).to be(false)
        event = StevensedSisEvent.sole
        expect(event.payload).to eq('id' => "agr_#{id}_removed", 'type' => 'submission.removed',
                                    'schema' => 1, 'created_at' => event.payload.fetch('created_at'),
                                    'request_id' => request_id, 'submission' => { 'id' => id })
      end
    end

    context 'when something fails right after the change' do
      let(:event_id) { "agr_#{submission.id}_archived" }

      def void!(target)
        body = { reason: 'Replaced by a new request.' }.to_json
        path = "/stevensed/sis/submissions/#{target.id}/void"
        post path, params: body, headers: sis_signed_headers('POST', path, body, key: secret)
      end

      def fail_webhooks
        allow(WebhookUrls).to receive(:enqueue_events).and_raise(RedisClient::CannotConnectError)
      end

      def expect_sent_by_the_sweep(id)
        expect(StevensedSisEventJob.jobs).to be_empty
        travel 10.minutes
        StevensedSisSweepJob.new.perform
        expect(StevensedSisEventJob.jobs.pluck('args').flatten).to eq([{ 'event_id' => id }])
      end

      it 'answers a void that is saved while the job queue is down, and sends its event later' do
        create(:webhook_url, account:, events: %w[submission.archived])
        queue_down { void!(submission) }

        expect(response).to have_http_status(:ok)
        expect(submission.reload.archived_at).to be_present
        expect_sent_by_the_sweep(event_id)
      end

      it 'answers a decline that is saved while the job queue is down, and sends its event later' do
        create(:webhook_url, account:, events: %w[form.declined])
        parent = submission.submitters.first
        queue_down { post submit_form_decline_index_path(parent.slug), params: { reason: 'Not now.' } }

        expect(response).to redirect_to(submit_form_path(parent.slug))
        id = "agr_#{submission.id}_declined_#{parent.id}"
        expect(StevensedSisEvent.find(id).payload['declined']).to eq('role' => 'Parent', 'reason' => 'Not now.')
        expect_sent_by_the_sweep(id)
      end

      it 'leaves an event that was tried to its own retries' do
        void!(submission)
        StevensedSisEventJob.clear
        StevensedSisEvent.find(event_id).update!(attempts: 1)
        travel 10.minutes
        StevensedSisSweepJob.new.perform
        expect(StevensedSisEventJob.jobs).to be_empty
      end

      it 'stores a missing event when a void is repeated' do
        void!(submission)
        StevensedSisEvent.delete_all

        void!(submission)
        expect(StevensedSisEvent.find(event_id).payload['archived'])
          .to eq('by' => 'sis', 'reason' => 'Replaced by a new request.')
      end

      it 'has stored the event of an archive by staff, by the API, and by the form sync' do
        fail_webhooks
        sign_in(staff)
        api = { headers: { 'x-auth-token': staff.access_token.token } }
        changes = [
          ->(s) { delete submission_path(s), params: { archive_reason: 'duplicate' } },
          ->(s) { delete "/api/submissions/#{s.id}", **api },
          ->(s) { put "/api/submissions/#{s.id}", params: { archived: true }.to_json, **api },
          ->(_) { Stevensed::SisEvents.archive_replaced!(frm105) }
        ]

        changes.each do |change|
          target = sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first
          expect { change.call(target) }.to raise_error(RedisClient::CannotConnectError)
          expect(target.reload.archived_at).to be_present
          expect(StevensedSisEvent.exists?("agr_#{target.id}_archived")).to be(true)
        end
      end

      it 'has stored the event of a form voided for the wrong age version before the email' do
        parent = submission.submitters.first
        allow(Stevensed::ConsentMailer).to receive(:wrong_version_email).and_raise(RedisClient::CannotConnectError)
        dob = 30.years.ago.to_date.iso8601

        expect { post submit_form_esign_consent_index_path(parent.slug), params: { step: 'dob', dob: } }
          .to raise_error(RedisClient::CannotConnectError)
        expect(submission.reload.archived_at).to be_present
        expect(StevensedSisEvent.find(event_id).payload['archived'])
          .to eq('by' => 'staff', 'reason' => 'The date of birth entered is for a different version of the form')
      end

      it 'undoes the change when the event cannot be stored' do
        allow(StevensedSisEvent).to receive(:create!).and_raise(ActiveRecord::StatementInvalid)

        expect { void!(submission) }.to raise_error(ActiveRecord::StatementInvalid)
        expect(submission.reload.archived_at).to be_nil
      end
    end

    it 'does not expire a form that the whole family has signed' do
      stevensed_form_template(account:, author: staff, external_id: 'FRM-108_v5.0',
                              fields: [['Parent', 'text', '1. Student legal name']])
      signed = sis_submissions(sis_request(form_key: 'FRM-108', version: '5.0', age: 10)).first
      signed.update!(expire_at: 1.minute.ago)
      expect(signed.expired?).to be(true)
      expect(Submission.expired).to eq([signed])

      signed.submitters.min_by(&:id).update!(completed_at: 1.day.ago)
      ProcessSubmissionExpiredJob.new.perform('submission_id' => signed.id)

      expect(StevensedSisEvent.count).to eq(0)
      expect(signed.reload.expired?).to be(false)
      expect(Submission.expired).to be_empty
      expect(Submission.pending).to eq([signed])
    end

    it 'records submission.expired' do
      submission.update!(expire_at: 1.minute.ago)

      ProcessSubmissionExpiredJob.new.perform('submission_id' => submission.id)

      expect(StevensedSisEvent.find("agr_#{submission.id}_expired").event_type).to eq('submission.expired')
    end
  end
end
