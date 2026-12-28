# frozen_string_literal: true

# A signature and a void at the same moment, each in its own database session. Whichever holds the submission's row
# lock first counts, and the other one, which was waiting for that lock, is refused.
describe 'StevensED SIS void and signature at once' do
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

  around do |example|
    with_env(Stevensed::Sis::SECRET_ENV => secret) { example.run }
  ensure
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

  def waiting_for_lock?
    ActiveRecord::Base.connection.select_value(<<~SQL.squish).positive?
      SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
    SQL
  end

  # Runs `first` up to the point where `pause` is called, inside its transaction. Starts `second`, and lets `first`
  # finish once `second` waits for a lock (or after three seconds, when it does not wait).
  def race(pause:, first:, second:)
    reached = Queue.new
    resume = Queue.new
    receiver, method, only = pause
    allow(receiver).to receive(method).and_wrap_original do |original, *args, **options|
      if only.nil? || args.include?(only)
        reached << true
        resume.pop
      end
      original.call(*args, **options)
    end

    one = Thread.new { send(first, open_session) }
    reached.pop(timeout: 10) || raise('the first request never reached its pause')
    two = Thread.new { send(second, open_session) }
    waited = 30.times.any? { sleep(0.1) || waiting_for_lock? }
    resume << true

    [one.value, two.value, waited]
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
end
