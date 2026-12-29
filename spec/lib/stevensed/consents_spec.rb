# frozen_string_literal: true

describe Stevensed::Consents do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:, role: User::ADMIN_ROLE) }
  let(:request) do
    instance_double(ActionDispatch::Request, remote_ip: '127.0.0.1', user_agent: 'RSpec',
                                             session: instance_double(ActionDispatch::Request::Session, id: 'sid'),
                                             env: { 'warden' => instance_double(Warden::Proxy, user: nil) })
  end

  let(:frm102m) do
    build_template(external_id: 'FRM-102-M_v4.1', roles: ['Parent'], fields: lambda { |u|
      [field('10. Full legal name', 'text', u['Parent']),
       field('10. Email address for records and notices', 'text', u['Parent']),
       field('Parent — Printed name', 'text', u['Parent'])]
    })
  end

  let(:frm103m) do
    build_template(external_id: 'FRM-103-M_v7.1', roles: ['Parent', 'Parent 2', 'StevensED'], fields: lambda { |u|
      [field('Parent — Printed name', 'text', u['Parent']), field('1. Student date of birth', 'date', u['Parent'])]
    })
  end

  def field(name, type, role_uuid)
    { 'uuid' => SecureRandom.uuid, 'name' => name, 'type' => type, 'required' => true, 'submitter_uuid' => role_uuid,
      'areas' => [] }
  end

  def build_template(external_id:, roles:, fields: ->(_uuids) { [] }, name: nil)
    template = create(:template, account:, author:, only_field_types: %w[text])
    submitters = roles.map { |r| { 'name' => r, 'uuid' => SecureRandom.uuid } }
    uuids = submitters.to_h { |s| [s['name'], s['uuid']] }
    template.update!(external_id:, submitters:, fields: fields.call(uuids), name: name || external_id)
    template
  end

  def signer_for(template, role, email: 'pat@example.org', esign_consent: false)
    submission = create(:submission, template:, created_by_user: author)
    uuid = template.submitters.find { |s| s['name'] == role }['uuid']
    create(:submitter, submission:, uuid:, account:, email:, name: 'Pat', esign_consent:)
  end

  describe 'completion checks for SIS requests' do
    it 'keeps both ordinary signing paths unchanged and checks the same role on an SIS form' do
      signer = signer_for(frm103m, 'Parent')
      expect(described_class.accepted?(signer)).to be(false)
      expect(described_class.may_finish?(signer, nil)).to be(true)
      expect(described_class.may_be_finished_for?(signer)).to be(true)

      signer.update!(metadata: { Stevensed::Sis::SIS_KEY => true })
      expect(described_class.may_finish?(signer, nil)).to be(false)
      expect(described_class.may_be_finished_for?(signer)).to be(false)

      SubmissionEvent.create!(submitter: signer, event_type: :accept_esign_consent, data: {})
      expect(described_class.may_finish?(signer, nil)).to be(true)
      expect(described_class.may_be_finished_for?(signer)).to be(true)
    end

    it 'archives the ordinary wrong-age version without an SIS archive reason or event' do
      signer = signer_for(frm103m, 'Parent')
      mail = instance_double(ActionMailer::MessageDelivery, deliver_later!: nil)
      allow(Stevensed::ConsentMailer).to receive(:wrong_version_email).and_return(mail)

      expect do
        described_class.void!(signer, described_class.context(signer), 'adult')
      end.not_to change(StevensedSisEvent, :count)

      expect(signer.submission.reload.archived_at).to be_present
      expect(Stevensed::Records.archive_info(signer.submission)).to be_nil
      expect(signer.reload.metadata.dig('stevensed_voided', 'student_age')).to eq('adult')
      expect(mail).to have_received(:deliver_later!).once
    end
  end

  describe '.context and .band_matches?' do
    it 'classifies family, staff and general envelopes and their versions' do
      expect(described_class.context(signer_for(frm103m, 'Parent')).to_h)
        .to include(audience: 'family', variant: 'minor', minor_signer: false)
      expect(described_class.context(signer_for(frm103m, 'StevensED')).audience).to eq('staff')

      offer = build_template(external_id: nil, roles: %w[Employer Candidate], name: 'Offer Letter')
      expect(described_class.context(signer_for(offer, 'Candidate')).audience).to eq('general')

      acknowledgment = build_template(external_id: 'FRM-106-M_v6.1', roles: %w[Parent Student])
      expect(described_class.context(signer_for(acknowledgment, 'Student')).minor_signer).to be(true)
    end

    it 'matches the student age band to the envelope version' do
      minor = described_class::Context.new(variant: 'minor', packet: false)
      minor_packet = described_class::Context.new(variant: 'minor', packet: true)
      child = described_class::Context.new(variant: 'child', packet: false)
      adult = described_class::Context.new(variant: 'adult', packet: false)

      expect(described_class.band_matches?(minor, 'under_13')).to be(true)
      expect(described_class.band_matches?(minor, 'adult')).to be(false)
      expect(described_class.band_matches?(minor_packet, 'under_13')).to be(false)
      expect(described_class.band_matches?(child, 'under_18')).to be(false)
      expect(described_class.band_matches?(adult, 'adult')).to be(true)
      expect(described_class.age_band(Date.new(2008, 11, 27), today: Date.new(2026, 11, 26))).to eq('under_18')
      expect(described_class.age_band(Date.new(2008, 11, 26), today: Date.new(2026, 11, 26))).to eq('adult')
    end
  end

  describe '.prepare' do
    it 'asks a family signer for the student date of birth, then for the consent form' do
      frm102m
      signer = signer_for(frm103m, 'Parent')

      expect(described_class.prepare(signer, request)).to eq(:dob)

      described_class.store_age!(signer, Date.new(2015, 3, 1), 'under_13')
      dob_field = signer.submission.template_fields.find { |f| f['type'] == 'date' }

      expect(signer.reload.values[dob_field['uuid']]).to eq('2015-03-01')
      expect(described_class.prepare(signer, request)).to eq(:sign_consent)
    end

    it 'shows no gate on the consent form itself' do
      signer = signer_for(frm102m, 'Parent')

      expect(described_class.prepare(signer, request)).to eq(:none)
      expect(signer.submission_events.find_by!(event_type: :accept_esign_consent).data['source']).to eq('in_envelope')
    end

    it 'falls back to the checkbox when no consent form is published' do
      signer = signer_for(build_template(external_id: nil, roles: ['Candidate'], name: 'Offer Letter'), 'Candidate')

      expect(described_class.prepare(signer, request)).to eq(:checkbox)
    end

    it 'accepts a consent on file, records it in the audit event and carries the legal name' do
      signer = signer_for(frm103m, 'Parent', email: 'Pat@Example.org')
      described_class.store_age!(signer, Date.new(2012, 1, 1), 'under_18')
      StevensedEsignConsent.create!(account:, email: 'pat@example.org', kind: 'family_minor', form_key: 'FRM-102-M',
                                    form_version: '4.1', legal_name: 'Patricia Q. Example', source: 'manual',
                                    signed_at: 1.day.ago)

      expect(described_class.prepare(signer, request)).to eq(:none)

      event = signer.submission_events.find_by!(event_type: :accept_esign_consent)
      name_field = signer.submission.reload.template_fields.find { |f| f['name'] == 'Parent — Printed name' }

      expect(event.data).to include('consent_form' => 'FRM-102-M v4.1', 'student_age' => 'under_18')
      expect(signer.reload.name).to eq('Patricia Q. Example')
      expect(signer.values[name_field['uuid']]).to eq('Patricia Q. Example')
      expect(name_field['readonly']).to be(true)
      expect(signer.submission.template_schema).to eq(frm103m.schema)
      expect(signer.submission.template_submitters).to be_present
      expect(described_class.audit_line(event)).to include('FRM-102-M v4.1', 'Student age confirmed: 13 to 17')
    end

    it 'ignores a withdrawn consent' do
      frm102m
      signer = signer_for(frm103m, 'Parent')
      described_class.store_age!(signer, Date.new(2012, 1, 1), 'under_18')
      StevensedEsignConsent.create!(account:, email: signer.email, kind: 'family_minor', form_key: 'FRM-102-M',
                                    legal_name: 'Pat', source: 'manual', signed_at: 1.day.ago,
                                    withdrawn_at: Time.current)

      expect(described_class.prepare(signer, request)).to eq(:sign_consent)
    end

    it 'lets a minor student sign only once a parent consent is on file, and asks the parent otherwise' do
      frm102m
      template = build_template(external_id: 'FRM-106-M_v6.1', roles: %w[Parent Student])
      submission = create(:submission, template:, created_by_user: author)
      parent = create(:submitter, submission:, uuid: template.submitters.first['uuid'], account:,
                                  email: 'parent@example.org')
      student = create(:submitter, submission:, uuid: template.submitters.second['uuid'], account:,
                                   email: 'student@example.org', esign_consent: false)
      parent.submission_events.destroy_all

      expect(described_class.prepare(student, request)).to eq(:parent_required)
      expect(Submitter.where(email: 'parent@example.org').joins(:submission)
                      .exists?(submissions: { template_id: frm102m.id })).to be(true)

      StevensedEsignConsent.create!(account:, email: 'parent@example.org', kind: 'family_minor', form_key: 'FRM-102-M',
                                    legal_name: 'Parent Example', source: 'manual', signed_at: 1.day.ago)

      expect(described_class.prepare(student, request)).to eq(:none)
      expect(student.submission_events.find_by!(event_type: :accept_esign_consent).data['via_parent']).to be(true)
    end
  end

  describe 'which consent still counts' do
    let(:frm601) { build_template(external_id: 'FRM-601_v1.1', roles: ['Signer']) }
    let(:offer) { build_template(external_id: nil, roles: %w[Employer Candidate], name: 'Offer Letter') }

    def sign_consent(email, at: 1.week.ago)
      signer = signer_for(frm601, 'Signer', email:)
      signer.submission.update!(source: 'invite')
      signer.update!(completed_at: at)
      described_class.record_from_submitter(signer)
    end

    def sso(email:, sub: 'u_pat')
      { 'user_id' => 1, 'issuer' => 'https://auth.example.org', 'sub' => sub, 'email' => email,
        'at' => Time.current.iso8601 }
    end

    it 'does not ask again for a form the consent covers, asks for a family form, and asks once withdrawn' do
      consent = sign_consent('pat@example.org')

      expect(described_class.prepare(signer_for(offer, 'Candidate'), request)).to eq(:none)

      frm102m
      family = signer_for(frm103m, 'Parent')
      described_class.store_age!(family, Date.new(2012, 1, 1), 'under_18')
      expect(described_class.prepare(family, request)).to eq(:sign_consent)

      consent.update!(withdrawn_at: Time.current)
      expect(described_class.prepare(signer_for(offer, 'Candidate'), request)).to eq(:sign_consent)
    end

    it 'does not revive an earlier consent, registered or not, once a later one is withdrawn' do
      registered = sign_consent('pat@example.org', at: 3.weeks.ago)
      signer_for(frm601, 'Signer').update!(completed_at: 2.weeks.ago)
      sign_consent('pat@example.org').update!(withdrawn_at: 1.day.ago)

      expect(described_class.on_file(account, 'pat@example.org', ['general'])).to be_nil
      expect(registered.reload).not_to be_in_effect

      again = sign_consent('pat@example.org', at: 1.hour.ago)
      expect(described_class.on_file(account, 'pat@example.org', ['general'])).to eq(again)
      expect(again).to be_in_effect
    end

    it 'keeps a withdrawal to its own kind, and counts a paper consent recorded after it' do
      general = sign_consent('pat@example.org')
      family = { account:, email: 'pat@example.org', kind: 'family_minor', form_key: 'FRM-102-M', legal_name: 'Pat',
                 source: 'manual' }
      StevensedEsignConsent.create!(**family, signed_at: 1.week.ago, withdrawn_at: 1.minute.ago)

      expect(described_class.on_file(account, 'pat@example.org', ['general'])).to eq(general)
      expect(described_class.on_file(account, 'pat@example.org', ['family_minor'])).to be_nil

      paper = StevensedEsignConsent.create!(**family, signed_at: Time.zone.today.beginning_of_day)
      expect(described_class.on_file(account, 'pat@example.org', ['family_minor'])).to eq(paper)
    end

    it 'counts a consent from an earlier address only for the account that signed it' do
      sign_consent('pat@example.org')
      Stevensed::AgreementLinks.link!(Stevensed::AgreementLinks.identity(sso(email: 'pat@example.org')), account)

      open_offer = -> { signer_for(offer, 'Candidate', email: 'pat.new@example.org') }

      expect(described_class.prepare(open_offer.call, request)).not_to eq(:none)
      expect(described_class.prepare(open_offer.call, request, sso: sso(email: 'pat.new@example.org', sub: 'u_other')))
        .not_to eq(:none)
      expect(described_class.prepare(signer_for(offer, 'Candidate', email: 'robin@example.org'), request,
                                     sso: sso(email: 'pat.new@example.org'))).not_to eq(:none)
      expect(described_class.prepare(open_offer.call, request, sso: sso(email: 'pat.new@example.org'))).to eq(:none)
    end
  end

  describe '.start_consent! and .record_from_submitter' do
    it 'opens the consent form for the signer and registers it with the legal name when signed' do
      frm102m
      signer = signer_for(frm103m, 'Parent')
      consent_signer = described_class.start_consent!(signer, 'family_minor', 'https://example.org/s/back')
      name_field = frm102m.fields.find { |f| f['name'] == '10. Full legal name' }

      expect(consent_signer.submission.template).to eq(frm102m)
      expect(consent_signer.preferences['completed_redirect_url']).to eq('https://example.org/s/back')
      expect(described_class.start_consent!(signer, 'family_minor', 'https://example.org/s/back')).to eq(consent_signer)

      consent_signer.update!(completed_at: Time.current,
                             values: consent_signer.values.merge(name_field['uuid'] => 'Patricia Example'))
      consent = described_class.record_from_submitter(consent_signer)

      expect(consent).to have_attributes(kind: 'family_minor', form_key: 'FRM-102-M', form_version: '4.1',
                                         legal_name: 'Patricia Example', email: 'pat@example.org', source: 'signed')
      expect(described_class.on_file(account, 'PAT@example.org', ['family_adult'])).to eq(consent)
    end
  end

  describe '.store_age!' do
    it 'fills the student age in years alongside the date of birth' do
      template = build_template(external_id: 'FRM-104-M_v2.0', roles: %w[Parent], fields: lambda { |u|
        [field('1. Student date of birth', 'date', u['Parent']), field('2. Student age', 'text', u['Parent'])]
      })
      signer = signer_for(template, 'Parent')

      described_class.store_age!(signer, Date.new(2012, 11, 27), 'under_18', today: Date.new(2026, 11, 26))

      dob_field, age_field = template.fields

      expect(signer.reload.values).to include(dob_field['uuid'] => '2012-11-27', age_field['uuid'] => '13')
      expect(signer.metadata['stevensed_student_age']).to eq('under_18')
    end
  end

  describe 'legal name prefill' do
    def consent_on_file(email, kind)
      StevensedEsignConsent.create!(account:, email:, kind:, form_key: described_class::CONSENT_FORMS.fetch(kind),
                                    legal_name: 'Jordan Q. Example', source: 'manual', signed_at: 1.day.ago)
    end

    it 'fills the student name for an adult student signing their own Adult document' do
      template = build_template(external_id: 'FRM-103-A_v7.1', roles: %w[Student StevensED], fields: lambda { |u|
        [field('3. Student name', 'text', u['Student']), field('Student — Printed name', 'text', u['Student'])]
      })
      signer = signer_for(template, 'Student', email: 'jordan@example.org')
      described_class.store_age!(signer, Date.new(2000, 1, 1), 'adult')
      consent_on_file('jordan@example.org', 'family_adult')

      expect(described_class.prepare(signer, request)).to eq(:none)

      values = signer.reload.values
      expect(template.fields.map { |f| values[f['uuid']] }).to eq(['Jordan Q. Example'] * 2)
    end

    it 'does not fill the student name when a parent signs for a minor' do
      template = build_template(external_id: 'FRM-103-M_v7.1', roles: %w[Parent StevensED], fields: lambda { |u|
        [field('3. Student name', 'text', u['Parent']), field('Parent — Printed name', 'text', u['Parent'])]
      })
      signer = signer_for(template, 'Parent', email: 'jordan@example.org')
      described_class.store_age!(signer, Date.new(2012, 1, 1), 'under_18')
      consent_on_file('jordan@example.org', 'family_minor')

      expect(described_class.prepare(signer, request)).to eq(:none)

      student_name, printed_name = template.fields
      values = signer.reload.values
      expect(values[student_name['uuid']]).to be_blank
      expect(values[printed_name['uuid']]).to eq('Jordan Q. Example')
    end
  end

  describe 'documents copy of a signed consent' do
    let(:delivery) { instance_double(ActionMailer::MessageDelivery, deliver_later!: true) }

    before do
      allow(SubmitterMailer).to receive_messages(completed_email: delivery, documents_copy_email: delivery)
    end

    it 'sends the consent signer a copy, as for any other signed document' do
      frm102m
      consent_signer = described_class.start_consent!(signer_for(frm103m, 'Parent'), 'family_minor', nil)
      consent_signer.update!(completed_at: Time.current)

      expect(consent_signer.preferences).not_to have_key('send_email')

      ProcessSubmitterCompletionJob.new.send(:enqueue_completed_emails, consent_signer)

      expect(SubmitterMailer).to have_received(:documents_copy_email)
        .with(consent_signer, to: a_string_including('pat@example.org'), sig: true)
    end

    it 'sends the copy even when the account has turned documents copy emails off (signers must keep a copy)' do
      create(:account_config, account:, key: AccountConfig::SUBMITTER_DOCUMENTS_COPY_EMAIL_KEY,
                              value: { 'enabled' => false })
      frm102m
      consent_signer = described_class.start_consent!(signer_for(frm103m, 'Parent'), 'family_minor', nil)
      consent_signer.update!(completed_at: Time.current)

      ProcessSubmitterCompletionJob.new.send(:enqueue_completed_emails, consent_signer)

      expect(SubmitterMailer).to have_received(:documents_copy_email)
        .with(consent_signer, to: a_string_including('pat@example.org'), sig: true)
    end
  end
end
