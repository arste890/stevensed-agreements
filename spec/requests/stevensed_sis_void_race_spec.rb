# frozen_string_literal: true

# Two of a signature, a refusal, a void, and the form sync's archive at the same moment, each in its own database
# session. Whichever holds the submission's row lock first counts, and the other one, which was waiting, is refused.
describe 'StevensED SIS form changed twice at once' do
  self.use_transactional_tests = false # the two sessions must see each other's rows

  let(:secret) { 'test-sis-secret' }
  let(:submission) do
    account = create(:account)
    staff = create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org')
    create(:encrypted_config, account:, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
    stevensed_form_template(account:, author: staff, external_id: 'FRM-105-M_v5.0', roles: %w[Parent],
                            fields: [['Parent', 'text', '1. Legal name']])
    sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first
  end
  let(:parent) { submission.submitters.first }

  let(:student_slug) do
    account = submission.account
    staff = submission.template.author
    stevensed_form_template(account:, author: staff, external_id: 'FRM-102-M_v4.1', roles: %w[Parent],
                            fields: [['Parent', 'text', '10. Full legal name']])
    stevensed_form_template(account:, author: staff, external_id: 'FRM-106-M_v7.0', roles: %w[Parent Student],
                            fields: [['Parent', 'text', '1. Student legal name'], ['Student', 'text', '2. Initials']])
    form = sis_submissions(sis_request(form_key: 'FRM-106-M', version: '7.0', roles: %w[Parent Student])).first
    form.submitters.max_by(&:id).slug
  end

  # Every session gives up on a lock after ten seconds, and each example after a minute, so a failure never hangs.
  around do |example|
    pool = ActiveRecord::Base.connection_pool
    with_env(Stevensed::Sis::SECRET_ENV => secret, 'PGOPTIONS' => '-c lock_timeout=10s') do
      pool.disconnect!
      Timeout.timeout(60) { example.run }
    end
  ensure
    pool.disconnect!
    connection = ActiveRecord::Base.connection
    connection.truncate_tables(*(connection.tables - %w[schema_migrations ar_internal_metadata]))
  end

  before { post submit_form_esign_consent_index_path(parent.slug), params: { step: 'checkbox', agree: '1' } }

  def void!(session)
    path = "/stevensed/sis/submissions/#{submission.id}/void"
    body = { reason: 'Replaced by a new request.' }.to_json
    session.post(path, params: body, headers: sis_signed_headers('POST', path, body, key: secret))
    session.response
  end

  def sign!(session)
    session.put(submit_form_path(parent.slug), params: { completed: 'true', values: {} })
    session.response
  end

  def decline!(session)
    session.post(submit_form_decline_index_path(parent.slug), params: { reason: 'Not now.' })
    session.follow_redirect! while session.response.redirect?
    session.response
  end

  def replace_version!(_session)
    Stevensed::SisEvents.archive_replaced!(submission.template)
  end

  def signature_first(second)
    race(pause: [SubmissionEvents, :create_with_tracking_data, 'complete_form'], first: :sign!, second:)
  end

  def expect_signed_once
    expect(parent.reload).to have_attributes(completed_at: be_present, declined_at: nil)
    expect(submission.reload.archived_at).to be_nil
    expect(parent.submission_events.where(event_type: 'complete_form').count).to eq(1)
  end

  def waiting_for_lock?
    ActiveRecord::Base.connection.select_value(<<~SQL.squish).positive?
      SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
    SQL
  end

  # Runs `first` up to the point where `pause` is first called, inside its transaction. Starts `second`, and lets `first`
  # finish once `second` waits for a lock (or after three seconds, when it does not wait).
  def race(pause:, first:, second:)
    reached = Queue.new
    resume = Queue.new
    receiver, method, only = pause
    paused = false
    allow(receiver).to receive(method).and_wrap_original do |original, *args, **options|
      if !paused && (only.nil? || args.include?(only))
        paused = true
        reached << true
        resume.pop(timeout: 10)
      end
      original.call(*args, **options)
    end

    one = Thread.new { send(first, open_session) }
    reached.pop(timeout: 10) || raise('the first request never reached its pause')
    two = Thread.new { send(second, open_session) }
    waited = 30.times.any? do
      sleep(0.1)
      waiting_for_lock?
    end
    resume << true

    [one, two].each { |thread| thread.join(20) || raise('a request did not finish') }
    [one.value, two.value, waited]
  ensure
    [one, two].compact.each(&:kill)
  end

  def correct!(session)
    headers = { 'x-auth-token': submission.template.author.access_token.token }
    session.put("/api/submitters/#{parent.id}", headers:, params: { email: "corrected-#{parent.email}" }, as: :json)
    session.response
  end

  def consent!(session)
    session.post(submit_form_esign_consent_index_path(parent.slug), params: { step: 'checkbox', agree: '1' })
    session.response
  end

  def refuse_old_link!(session)
    session.post(submit_form_decline_index_path(parent.slug), params: { reason: 'Not now.' })
    session.response
  end

  def view_old_link!(session)
    token = Submitter.signed_id_verifier.generate(parent.slug, purpose: :view_form, expires_in: 1.minute)
    session.post(submit_form_view_index_path(parent.slug), params: { v: token })
    session.response
  end

  def click_old_link!(session)
    token = SubmissionEvents.build_tracking_param(parent, 'click_email')
    session.post(submit_form_click_email_path(parent.slug), params: { t: token })
    session.response
  end

  %i[view_old_link! click_old_link!].each do |action|
    it "does not credit #{action} to the new signer after a correction", sidekiq: :fake do
      changed, stale, waited = race(pause: [Stevensed::SisInvitations, :correct_address],
                                    first: :correct!, second: action)

      expect(waited).to be(true)
      expect(changed).to have_http_status(:ok)
      expect(stale).to have_http_status(:forbidden)
      expect(parent.reload.opened_at).to be_nil
      expect(parent.submission_events.where(event_type: %w[view_form click_email])).to be_empty
    end
  end

  %i[sign! consent! refuse_old_link!].each do |action|
    it "rejects an old link for #{action} when the correction took the lock first", sidekiq: :fake do
      old_link = parent.slug
      accepted = parent.submission_events.where(event_type: 'accept_esign_consent').count
      changed, stale, waited = race(pause: [Stevensed::SisInvitations, :correct_address],
                                    first: :correct!, second: action)

      expect(waited).to be(true)
      expect(changed).to have_http_status(:ok)
      expect(stale).to have_http_status(action == :refuse_old_link! ? :redirect : :unprocessable_content)
      expect(parent.reload.slug).not_to eq(old_link)
      expect(parent).to have_attributes(completed_at: nil, declined_at: nil)
      expect(parent.submission_events.where(event_type: %w[start_form complete_form decline_form])).to be_empty
      expect(parent.submission_events.where(event_type: 'accept_esign_consent').count).to eq(accepted)
    end
  end

  def ask_parent!(session)
    session.post(submit_form_esign_consent_index_path(student_slug), params: { step: 'checkbox', agree: '1' })
    session.response
  end

  it 'queues one parent invitation when two student visits overlap', sidekiq: :fake do
    student = Submitter.find_by!(slug: student_slug)
    allow(SendSubmitterInvitationEmailJob).to receive(:perform_async).and_return('sample-job')

    one, two, waited = race(pause: [Stevensed::Consents, :queue_parent_request],
                            first: :ask_parent!, second: :ask_parent!)
    expect(waited).to be(true)
    expect([one, two]).to all(have_http_status(:unprocessable_content))
    expect(SendSubmitterInvitationEmailJob).to have_received(:perform_async).once
    expect(student.reload.metadata['stevensed_parent_consent_requested']).to be_present
  end

  it 'commits an uncertain claim before delivery so a second worker cannot invite the same signer' do
    Stevensed::SisInvitations.prepare!(parent, 'email')
    id = parent.id
    reached = Queue.new
    resume = Queue.new
    mail = instance_double(ActionMailer::MessageDelivery)
    allow(SubmitterMailer).to receive(:invitation_email).and_return(mail)
    allow(mail).to receive(:message).and_return(Mail.new)
    allow(mail).to receive(:deliver_now!) do
      reached << true
      resume.pop(timeout: 10)
    end
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        SendSubmitterInvitationEmailJob.new.perform('submitter_id' => id)
      end
    end
    reached.pop(timeout: 10) || raise('The first worker did not reach delivery.')
    expect(parent.reload.sis_invitation_state).to eq('uncertain')
    expect(parent.sent_at).to be_nil
    SendSubmitterInvitationEmailJob.new.perform('submitter_id' => id)
    resume << true
    worker.value
    expect(mail).to have_received(:deliver_now!).once
    expect(parent.reload.sis_invitation_state).to eq('sent')
    expect(parent.submission_events.where(event_type: 'send_email').count).to eq(1)
  ensure
    resume << true if resume
    worker&.join(15)
  end

  it 'refuses the void when the signature holds the lock first' do
    signed, voided, waited = race(pause: [SubmissionEvents, :create_with_tracking_data, 'complete_form'],
                                  first: :sign!, second: :void!)

    expect(waited).to be(true)
    expect(signed).to have_http_status(:ok)
    expect(voided).to have_http_status(:unprocessable_content)
    expect(voided.parsed_body['error']).to eq('already_signed')
    expect(parent.reload.completed_at).to be_present
    expect(submission.reload.archived_at).to be_nil
  end

  it 'refuses the signature when the void holds the lock first' do
    voided, signed, waited = race(pause: [Stevensed::Records, :archive!], first: :void!, second: :sign!)

    expect(waited).to be(true)
    expect(voided).to have_http_status(:ok)
    expect(signed).to have_http_status(:unprocessable_content)
    expect(signed.parsed_body['error']).to eq(I18n.t('form_has_been_archived'))
    expect(parent.reload.completed_at).to be_nil
    expect(submission.reload.archived_at).to be_present
    expect(parent.submission_events.where(event_type: 'complete_form')).to be_empty
  end

  it 'signs once when the same signer finishes in two tabs' do
    first, second, waited = signature_first(:sign!)

    expect(waited).to be(true)
    expect(first).to have_http_status(:ok)
    expect(second).to have_http_status(:unprocessable_content)
    expect(second.parsed_body['error']).to eq(I18n.t('form_has_been_completed_already'))
    expect_signed_once
  end

  it 'keeps the signature when the same signer declines in another tab' do
    signed, declined, waited = signature_first(:decline!)

    expect(waited).to be(true)
    expect(signed).to have_http_status(:ok)
    expect(declined).to have_http_status(:ok) # the page of a completed form
    expect(declined.request.path).to eq(submit_form_completed_path(parent.slug))
    expect_signed_once
    expect(StevensedSisEvent.where(event_type: 'submitter.declined')).to be_empty
  end

  it 'keeps the refusal when the same signer finishes in another tab' do
    declined, signed, waited = race(pause: [SubmissionEvents, :create_with_tracking_data, 'decline_form'],
                                    first: :decline!, second: :sign!)

    expect(waited).to be(true)
    expect(declined).to have_http_status(:ok)
    expect(signed).to have_http_status(:unprocessable_content)
    expect(signed.parsed_body['error']).to eq(I18n.t('form_has_been_declined'))
    expect(parent.reload).to have_attributes(completed_at: nil, declined_at: be_present)
  end

  it 'leaves a form signed while the form sync was replacing its version' do
    signed, _, waited = signature_first(:replace_version!)

    expect(waited).to be(true)
    expect(signed).to have_http_status(:ok)
    expect_signed_once
    expect(StevensedSisEvent.where(event_type: 'submission.archived')).to be_empty
  end

  it 'takes no lock for a form that is not from the SIS' do
    parent.update!(metadata: {})

    expect { Stevensed::Sis.lock_for_signature!(parent) }.not_to raise_error
    submission.update!(archived_at: Time.current)
    expect { Stevensed::Sis.lock_for_signature!(parent) }.not_to raise_error
  end
end
