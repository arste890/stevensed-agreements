# frozen_string_literal: true

# StevensED: a staff member signed in to StevensED who countersigns the StevensED slot for the company signs as its
# authorized official, so the consumer e-records consent step does not apply (Stevensed::Consents.official?).
describe 'StevensED official countersigning' do
  let!(:account) { create(:account) }
  let(:author) { create(:user, account:, role: User::ADMIN_ROLE) }
  let(:staff) do
    create(:user, account:, role: User::EDITOR_ROLE, email: 'registrar@example.org', first_name: 'Robin',
                  last_name: 'Registrar')
  end
  let(:template) do
    template = create(:template, account:, author:, only_field_types: %w[text])
    roles = [{ 'name' => 'Parent', 'uuid' => SecureRandom.uuid },
             { 'name' => 'StevensED', 'uuid' => SecureRandom.uuid }]
    fields = roles.map do |r|
      { 'uuid' => SecureRandom.uuid, 'name' => "#{r['name']} printed name", 'type' => 'text', 'required' => true,
        'submitter_uuid' => r['uuid'], 'areas' => template.fields.first['areas'] }
    end
    template.update!(external_id: 'FRM-103-M_v7.1', name: 'FRM-103-M Enrollment Agreement', submitters: roles,
                     fields:)
    template
  end
  let(:submission) { create(:submission, template:, created_by_user: author) }
  let(:parent) do
    create(:submitter, submission:, account:, uuid: template.submitters.first['uuid'], email: 'pat@example.org',
                       name: 'Pat Parent', esign_consent: false, metadata: { 'stevensed_student_age' => 'under_18' })
  end
  let(:countersigner) do
    create(:submitter, submission:, account:, uuid: template.submitters.second['uuid'], email: 'Registrar@example.org',
                       name: 'Robin Registrar', esign_consent: false)
  end

  # Signs in through the auth.stevensed.org callback (OpenID Connect provider "stevensed"), as staff do.
  def sso_sign_in(user, acr: nil)
    claims = Base64.urlsafe_encode64({ sub: "sub-#{user.id}", acr: }.compact.to_json, padding: false)
    auth = OmniAuth::AuthHash.new(provider: 'stevensed', uid: "sub-#{user.id}",
                                  info: { email: user.email, first_name: user.first_name, last_name: user.last_name },
                                  extra: { raw_info: { 'role' => 'staff', 'email_verified' => true } },
                                  credentials: { id_token: "e30.#{claims}.sig" })
    get '/auth/stevensed/callback', env: { 'omniauth.auth' => auth }
    expect(response).to redirect_to(root_path)
  end

  def gate_shown?
    response.body.include?('<esign-consent')
  end

  def accept_checkbox(submitter)
    post submit_form_esign_consent_index_path(submitter.slug), params: { step: 'checkbox', agree: '1' }
    expect(response).to have_http_status(:ok)
  end

  it 'keeps the ordinary checkbox behavior even when the SIS would require another step' do
    allow(Stevensed::Consents).to receive(:prepare).and_return(:parent_required)

    2.times { accept_checkbox(parent) }

    expect(Stevensed::Consents).not_to have_received(:prepare)
    expect(parent.submission_events.where(event_type: 'accept_esign_consent').count).to eq(1)
  end

  it 'keeps the consent step for a family signer, who records consent' do
    get submit_form_path(parent.slug)

    expect(gate_shown?).to be(true)
    expect(response.body).to include('I prefer paper copies')

    accept_checkbox(parent)

    expect(parent.submission_events.where(event_type: 'accept_esign_consent')).to exist
  end

  it 'keeps the consent step for a StevensED-role signer who is not signed in' do
    get submit_form_path(countersigner.slug)

    expect(gate_shown?).to be(true)
    expect(response.body).not_to include('You are signing for StevensED LLC.')

    accept_checkbox(countersigner)

    expect(countersigner.submission_events.where(event_type: 'accept_esign_consent')).to exist
    expect(countersigner.submission_events.where(event_type: 'stevensed_signed_as_official')).not_to exist
  end

  it 'keeps the consent step for a StevensED-role signer signed in as a different staff member' do
    sign_in(author)
    get submit_form_path(countersigner.slug)

    expect(gate_shown?).to be(true)
    expect(countersigner.submission_events.where(event_type: 'stevensed_signed_as_official')).not_to exist
  end

  it 'keeps the consent step for a signed-in family client account in the StevensED slot' do
    client = create(:user, account:, role: User::CLIENT_ROLE, email: 'registrar@example.org')
    sign_in(client)
    get submit_form_path(countersigner.slug)

    expect(gate_shown?).to be(true)
  end

  it 'keeps the consent step for a signed-in staff user signing a family role' do
    parent.update!(email: staff.email)
    sign_in(staff)
    get submit_form_path(parent.slug)

    expect(gate_shown?).to be(true)
    expect(parent.submission_events.where(event_type: 'stevensed_signed_as_official')).not_to exist
  end

  it 'lets a staff countersigner signed in through auth.stevensed.org sign for StevensED without the consent step' do
    sso_sign_in(staff, acr: 'urn:stevensed:acr:mfa')
    get submit_form_path(countersigner.slug)
    get submit_form_path(countersigner.slug)

    expect(response).to have_http_status(:ok)
    expect(gate_shown?).to be(false)
    expect(response.body).to include('You are signing for StevensED LLC.')

    events = countersigner.submission_events
    expect(events.where(event_type: 'accept_esign_consent')).not_to exist
    expect(events.where(event_type: 'stevensed_signed_as_official').count).to eq(1)

    event = events.find_by!(event_type: 'stevensed_signed_as_official')
    expect(event.data).to include('official_name' => 'Robin Registrar', 'user_id' => staff.id,
                                  'official_acr' => 'urn:stevensed:acr:mfa')

    text = Stevensed::Records.event_text(event, 'Robin Registrar')
    expect(text).to eq('<b>Signed for StevensED LLC as authorized official</b> (Robin Registrar, ' \
                       "#{I18n.t(User::EDITOR_ROLE)}, acr urn:stevensed:acr:mfa); consumer e-records consent " \
                       'not applicable ' \
                       '(ESIGN, 15 U.S.C. § 7001(c); UETA § 5(b))')

    # An event recorded with the earlier wording of the basis reads with the current citation.
    event.data = event.data.merge('basis' => 'ESIGN §101(c); UETA §5(b)')
    basis = '(ESIGN, 15 U.S.C. § 7001(c); UETA § 5(b))'
    expect(Stevensed::Records.event_text(event, 'Robin Registrar')).to end_with(basis)
    expect(Stevensed::Consents.official_audit_line(event)).to include(basis)

    countersigner.update!(completed_at: Time.current)
    expect(Stevensed::Consents.record_from_submitter(countersigner)).to be_nil
    expect(StevensedEsignConsent.where(submitter_id: countersigner.id)).not_to exist
  end

  it 'keeps the consent step for the same staff countersigner signed in with a password' do
    sign_in(staff)
    get submit_form_path(countersigner.slug)

    expect(gate_shown?).to be(true)
    expect(response.body).not_to include('You are signing for StevensED LLC.')
    expect(countersigner.submission_events.where(event_type: 'stevensed_signed_as_official')).not_to exist
  end

  it 'keeps the consent step when a password sign-in follows an SSO sign-in in the same browser' do
    sso_sign_in(staff)
    sign_out(staff)
    sign_in(staff)
    get submit_form_path(countersigner.slug)

    expect(gate_shown?).to be(true)
    expect(countersigner.submission_events.where(event_type: 'stevensed_signed_as_official')).not_to exist
  end

  it 'does not treat a later password sign-in through the sign-in form as an SSO session' do
    sso_sign_in(staff)
    delete destroy_user_session_path
    post user_session_path, params: { user: { email: staff.email, password: 'password' } }
    expect(controller.current_user).to eq(staff)
    get submit_form_path(countersigner.slug)

    expect(gate_shown?).to be(true)
    expect(countersigner.submission_events.where(event_type: 'stevensed_signed_as_official')).not_to exist
  end

  it 'lists the official signing in the audit log' do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
    sso_sign_in(staff)
    get submit_form_path(countersigner.slug)

    [parent, countersigner].each do |submitter|
      submitter.update!(completed_at: Time.current)
      SubmissionEvent.create!(submitter:, submission:, event_type: :complete_form, data: { ip: '198.51.100.7' })
    end

    io = StringIO.new
    Submissions::GenerateAuditTrail.build_audit_trail(submission.reload).write(io, validate: false)
    text = Pdfium::Document.open_bytes(io.string) do |doc|
      Array.new(doc.page_count) { |i| doc.get_page(i).then { |page| page.text.tap { page.close } } }
    end.join("\n").gsub(/\s+/, ' ')

    expect(text).to include('Signed for StevensED LLC as authorized official')
    expect(text).to include('consumer e-records consent not applicable')
    expect(text).to include('Not applicable, signed for StevensED LLC as authorized official')
  end
end
