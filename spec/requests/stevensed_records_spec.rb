# frozen_string_literal: true

describe 'Signed records and archived templates' do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account:, role: User::ADMIN_ROLE) }
  let(:template) { create(:template, account:, author: admin, only_field_types: %w[text]) }
  let!(:record) do
    submission = create(:submission, template:, created_by_user: admin, completed_at: 1.day.ago)
    create(:submitter, submission:, account:, uuid: template.submitters.first['uuid'], email: 'family@example.org',
                       completed_at: 1.day.ago)
    submission
  end

  before { sign_in(admin) }

  it 'keeps a record active when its template is archived as a superseded version' do
    template.update!(archived_at: Time.current)

    get submissions_path
    expect(response.body).to include(%(id="submission_#{record.id}"), 'Signed on an earlier form version')

    get submissions_archived_index_path
    expect(response.body).not_to include(%(id="submission_#{record.id}"))
  end

  it 'archives a record only with a recorded reason, and lists it under Archived' do
    delete submission_path(record), params: { archive_reason: 'entered_in_error', archive_note: 'Wrong family' }

    expect(record.reload.archived_at).to be_present
    expect(record.submission_events.find_by!(event_type: 'stevensed_archived').data)
      .to include('reason' => 'entered_in_error', 'note' => 'Wrong family')

    get submissions_archived_index_path
    expect(response.body).to include(%(id="submission_#{record.id}"), 'Reason: Entered in error')

    get submissions_path
    expect(response.body).not_to include(%(id="submission_#{record.id}"))
  end

  describe 'Replaced by a newer version' do
    def consent_form(version, email: 'family@example.org', name: 'Pat Lee', completed_at: Time.current, student: nil)
      template = stevensed_form_template(account:, author: admin, external_id: "FRM-108_v#{version}",
                                         fields: [['Parent', 'text', '1. Student legal name']])
      metadata = { Stevensed::Sis::SIS_KEY => true, Stevensed::Sis::STUDENT_ID_KEY => student }.compact
      form = stevensed_envelope(template, metadata:, family_email: email, staff_email: admin.email, completed_at:)
      form.update!(source: 'invite')
      form.submitters.min_by(&:id).update!(name:)
      form
    end

    let!(:earlier) { consent_form('4.6', completed_at: 2.days.ago, student: 'S1') }
    let(:question) { 'Does the newer record replace this one?' }

    around do |example|
      with_env(Stevensed::IdentityEvents::URL_ENV => 'https://identity.test/events',
               Stevensed::IdentityEvents::SECRET_ENV => 'test-secret') { example.run }
    end

    it 'keeps both records until staff choose the newer one, and is not a withdrawal', sidekiq: :fake do
      newer = consent_form('4.7')
      Stevensed::Records.supersede_earlier!(newer)
      expect(earlier.reload.archived_at).to be_nil

      get submission_path(earlier)
      expect(response.body).to include(question, '4.7', "Mark as replaced by #{Stevensed::Records.reference(newer)}")

      post submission_replacement_path(earlier), params: { newer_id: newer.id }
      follow_redirect!
      expect(response.body).to include('This record is marked as replaced.')
      expect(response.body).not_to include(question)

      expect(Stevensed::Records.archive_info(earlier.reload))
        .to include('kind' => 'superseded', 'superseded_by_submission_id' => newer.id, 'superseded_by_version' => '4.7')
      event = earlier.submission_events.find_by!(event_type: 'stevensed_superseded')
      expect(Stevensed::Records.event_text(event, 'Parent')).to include("envelope #{newer.id}", admin.full_name)
      expect(StevensedIdentityEventJob.jobs).to be_empty
      expect(StevensedSisEvent.count).to eq(0)

      get submission_path(earlier)
      expect(response.body).to include(Stevensed::Records.reference(newer))
      Stevensed::Records.archive_info(earlier.reload).then do |info|
        gone = earlier.preferences.merge('stevensed_archive' => info.merge('superseded_by_submission_id' => 0))
        earlier.update!(preferences: gone)
      end
      get submission_path(earlier)
      expect(response).to have_http_status(:ok)

      sign_out(admin)
      stevensed_sign_in(email: 'family@example.org', sub: 'u_family')
      get my_agreements_path
      expect(response.body).to include('Replaced by version 4.7')
    end

    it 'shows both names, and claims no single signer, when the newer form has another name', sidekiq: :fake do
      newer = consent_form('4.7', name: 'Pat Jordan', student: 'S1')
      Stevensed::Records.supersede_earlier!(newer)
      expect(earlier.reload.archived_at).to be_nil

      get submission_path(earlier)
      section = Nokogiri::HTML(response.body).at_css('.se-replacement').text.squish
      expect(section).to include(question, 'Signer Pat Lee', 'Signer Pat Jordan Differs from this record')

      post submission_replacement_path(earlier), params: { newer_id: newer.id }
      follow_redirect!
      expect(response.body).to include('This record is marked as replaced.')
      expect(response.body).not_to include('same person')
    end

    it 'says that no name is on record instead of calling a blank name different' do
      consent_form('4.7', name: nil, student: 'S1')

      get submission_path(earlier)
      section = Nokogiri::HTML(response.body).at_css('.se-replacement').text.squish
      expect(section).to include('Signer Pat Lee', 'Signer No name on record')
      expect(section).not_to include('Differs from')
    end

    it 'names who has not signed the newer form' do
      template = earlier.template
      template.submitters << { 'name' => 'Parent 2', 'uuid' => SecureRandom.uuid }
      earlier.update!(template_submitters: template.submitters)
      create(:submitter, submission: earlier, account:, uuid: template.submitters.last['uuid'], name: 'Kim Lee',
                         email: 'family@example.org', completed_at: 2.days.ago)
      newer = consent_form('4.7', student: 'S1')
      Stevensed::Records.supersede_earlier!(newer)

      get submission_path(earlier)
      section = Nokogiri::HTML(response.body).at_css('.se-replacement')
      expect(section.text.squish).to include('and that everyone has signed.', 'Kim Lee has not signed')
      expect(section.css('dt').map { |dt| dt.text.squish }.grep(/Signer/)).to eq(%w[Signers Signers])
      expect(response.body).not_to include('Pat Lee has not')
    end

    it 'shows both names when the SIS says a changed first name is the same person' do
      newer = consent_form('4.7', name: 'Robin Lee', student: 'S1')
      [earlier, newer].each do |form|
        signer = form.submitters.min_by(&:id)
        signer.update!(metadata: signer.metadata.merge('stevensed_person_id' => 'P1'))
      end

      get submission_path(earlier)
      expect(response.body).to include('Pat Lee', 'Robin Lee', 'Differs from this record')
    end

    it 'refuses a record that is not a newer version of the form signed by the same person for that student' do
      wrong = [consent_form('4.7', email: 'other@example.org'), consent_form('4.5'), consent_form('4.8', student: 'S2'),
               consent_form('4.9', name: 'Kim Lee'), record]

      get submission_path(earlier)
      expect(response.body).not_to include(question)

      wrong.each do |other|
        post submission_replacement_path(earlier), params: { newer_id: other.id }
        expect(flash[:alert]).to eq('Choose a newer signed version of this form.')
      end
      expect(earlier.reload.archived_at).to be_nil
    end

    it 'is refused to a viewer' do
      newer = consent_form('4.7')
      sign_in(create(:user, account:, role: User::VIEWER_ROLE))

      post submission_replacement_path(earlier), params: { newer_id: newer.id }
      expect(earlier.reload.archived_at).to be_nil
    end
  end
end
