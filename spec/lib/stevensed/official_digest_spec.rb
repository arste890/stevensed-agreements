# frozen_string_literal: true

describe Stevensed::OfficialDigest do
  let(:account) { create(:account) }
  let(:deliveries) { ActionMailer::Base.deliveries }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org') }
  let(:now) { Time.zone.parse('2026-12-10T15:00:00Z') }
  # Fixture values that must never reach the email.
  let(:parent_name) { 'Pat Fixtureparent' }
  let(:parent_email) { 'pat.fixture@example.org' }
  let(:student_name) { 'Sam Fixturestudent' }
  let(:birth_date) { '2016-04-09' }

  around do |example|
    with_env(described_class::ENABLED_ENV => 'true', described_class::ADDRESS_ENV => 'officials@example.org',
             Stevensed::SisCountersign::NAME_ENV => nil) do
      travel_to(now) { example.run }
    end
  end

  def form(external_id)
    stevensed_form_template(account:, author: staff, external_id:,
                            fields: [['Parent', 'text', '1. Student legal name'],
                                     ['Parent', 'date', '1. Student date of birth'],
                                     ['StevensED', 'text', 'StevensED — Printed name']])
  end

  def sis_submission(form_key, version)
    body = { 'request_id' => "sisreq_#{SecureRandom.alphanumeric(16)}",
             'student' => { 'sis_id' => 'S0001001', 'name' => student_name, 'birth_date' => birth_date, 'age' => 10 },
             'household_id' => 'H000123', 'step' => 'enrollment', 'delivery' => 'embed',
             'forms' => [{ 'form_key' => form_key, 'version' => version,
                           'signers' => [{ 'role' => 'Parent', 'person_id' => 'P0002002', 'name' => parent_name,
                                           'email' => parent_email }],
                           'values' => { '1. Student legal name' => student_name,
                                         '1. Student date of birth' => birth_date } }] }
    plans, refusal = Stevensed::SisRequests.plan(body)
    raise refusal.code if refusal

    Stevensed::SisRequests.create!(body, plans, raw_body: body.to_json).last.first.reload
  end

  def family_done!(submission, at: 2.hours.ago)
    submission.submitters.min_by(&:id).update!(completed_at: at)
    submission
  end

  before do
    form('FRM-108_v5.0')
    form('FRM-301-U13_v4.0')
    form('FRM-103-M_v8.0')
    form('FRM-106-M_v7.0')
    deliveries.clear
  end

  context 'with forms waiting' do
    let!(:waiting) do
      [family_done!(sis_submission('FRM-108', '5.0'), at: 3.days.ago),
       family_done!(sis_submission('FRM-301-U13', '4.0')),
       family_done!(sis_submission('FRM-103-M', '8.0')),
       family_done!(sis_submission('FRM-106-M', '7.0'))]
    end

    before do
      sis_submission('FRM-103-M', '8.0')
      family_done!(sis_submission('FRM-103-M', '8.0'), at: 5.minutes.ago)
      family_done!(sis_submission('FRM-108', '5.0')).update!(archived_at: Time.current)
      plain = create(:submission, template: Template.find_by(external_id: 'FRM-108_v5.0'), created_by_user: staff)
      Template.find_by(external_id: 'FRM-108_v5.0').submitters.each do |role|
        create(:submitter, submission: plain, account:, uuid: role['uuid'],
                           completed_at: role['name'] == 'Parent' ? 1.day.ago : nil)
      end
    end

    it 'sends one email with the three kinds and the right counts' do
      result = described_class.call

      expect(result).to include('sent' => true, 'counts' => { 'verification' => 2, 'countersign' => 1, 'other' => 1 })
      expect(deliveries.size).to eq(1)

      mail = deliveries.last
      body = mail.html_part&.body&.decoded || mail.body.decoded
      expect(mail.to).to eq(['officials@example.org'])
      expect(mail.subject).to include('4 forms to sign')
      expect(body).to include('FRM-108', 'FRM-301-U13', 'FRM-103-M', 'FRM-106-M', 'S0001001',
                              'Waiting since December 7', 'Waiting since December 10',
                              'Verify the parent’s identity', 'Check the family’s answers, then sign')
      waiting.each { |s| expect(body).to include("/submissions/#{s.id}") }
      expect(StevensedOfficialDigest.sole).to have_attributes(sent_on: Date.new(2026, 12, 10),
                                                              submission_ids: waiting.map(&:id))
    end

    it 'puts no names, email addresses, or dates of birth in the email' do
      described_class.call

      mail = deliveries.last
      text = [mail.subject, *mail.parts.map { |p| p.body.decoded }, mail.body.decoded].join("\n")

      [parent_name, 'Fixtureparent', parent_email, student_name, 'Fixturestudent', birth_date, '04/09/2016',
       'April 9, 2016', staff.email].each do |value|
        expect(text).not_to include(value)
      end
    end

    it 'leaves the day open for another attempt if the mail server fails' do
      mail = Stevensed::OfficialDigestMailer.digest_email(described_class.address, described_class.waiting)
      mail.message.raise_delivery_errors = false
      allow(mail.message.delivery_method).to receive(:deliver!).and_raise(Errno::ECONNREFUSED)
      allow(Stevensed::OfficialDigestMailer).to receive(:digest_email).and_return(mail)

      expect { described_class.call }.to raise_error(Errno::ECONNREFUSED)
      expect(StevensedOfficialDigest.count).to eq(0)
      allow(Stevensed::OfficialDigestMailer).to receive(:digest_email).and_call_original
      expect(described_class.call['sent']).to be(true)
      expect(deliveries.size).to eq(1)
    end

    it 'sends at most once a day' do
      described_class.call
      expect(described_class.call).to include('sent' => false, 'reason' => 'already sent today')
      expect(deliveries.size).to eq(1)

      travel 1.day
      expect(described_class.call['sent']).to be(true)
      expect(deliveries.size).to eq(2)
    end

    it 'sends nothing when switched off or without an address' do
      with_env(described_class::ENABLED_ENV => nil) { expect(described_class.call['sent']).to be(false) }
      with_env(described_class::ENABLED_ENV => 'false') { expect(described_class.call['sent']).to be(false) }
      with_env(described_class::ADDRESS_ENV => '') { expect(described_class.call['sent']).to be(false) }

      expect(deliveries).to be_empty
      expect(StevensedOfficialDigest.count).to eq(0)
    end
  end

  it 'keeps a form on the list after its expiry date when the family signed before it' do
    family_done!(sis_submission('FRM-108', '5.0')).update!(expire_at: 1.hour.ago)
    sis_submission('FRM-108', '5.0').update!(expire_at: 1.hour.ago)

    expect(described_class.waiting.size).to eq(1)
  end

  it 'sends nothing when nothing waits' do
    sis_submission('FRM-108', '5.0')

    expect(described_class.call).to include('sent' => false, 'reason' => 'nothing waits')
    expect(deliveries).to be_empty
  end
end
